module AppPass
  class Worker
    include Lifecycle

    BATCH_SIZE = 25
    RECONCILIATION_INTERVAL = 60.seconds

    Verification = Data.define(:permissions, :write_error, :read_error) do
      def error = read_error || write_error

      def rejected_write?
        write_error && !write_error.mutation_possible?
      end
    end

    def initialize(platform: AppPass.platform, config: AppPass.config, notifier: Notifier.new)
      @platform = platform
      @config = config
      @notifier = notifier
      @next_reconciliation_at = Time.current + RECONCILIATION_INTERVAL
      @scope_cursor = 0
    end

    def tick
      SystemSetting.write!("worker_heartbeat", Time.current.iso8601)
      process_emergency_revocation
      process_grants(expired_grants) { |grant| start_expiration(grant) }
      process_grants(due_revocations) { |grant| revoke(grant) }
      process_grants(AccessGrant.where(status: "activating")) { |grant| activate(grant) }
      process_grants(due_warnings) { |grant| warn_requester(grant) }
      deliver_notifications
      reconcile_scope if @next_reconciliation_at <= Time.current
    end

    private

    def process_emergency_revocation
      operation = SystemSetting.read("emergency_revocation")
      return unless operation

      scope = AccessGrant.where(status: EMERGENCY_STATUSES, id: ..operation.fetch("cutoff_id"))
      process_grants(scope) do |grant|
        queue_emergency_grant!(grant, operation) if EMERGENCY_STATUSES.include?(grant.status)
      end

      with_advisory_lock("emergency-revocation", wait: false) do
        if !scope.exists? && SystemSetting.read("emergency_revocation") == operation
          SystemSetting.write!("emergency_revocation", nil)
        end
      end
    end

    def queue_emergency_grant!(grant, operation)
      actor = User.find(operation.fetch("actor_id"))
      operation_id = operation.fetch("id")

      AccessGrant.transaction do
        kind = "emergency"
        if grant.status == "activating"
          grant.access_request.update!(status: "activation_failed")
          audit!("activation_cancelled", grant:, actor:, data: { operation_id: })
          notify!("activation_failed", grant:)
          kind = "activation_failure"
        end
        queue_revocation!(grant, kind:, actor:, operation_id:)
      end
    end

    def expired_grants
      AccessGrant.where(status: "active", expires_at: ..Time.current)
    end

    def due_revocations
      AccessGrant.where(status: %w[revoking revocation_failed], retry_at: ..Time.current)
    end

    def due_warnings
      AccessGrant.where(status: "active", warned_at: nil, warning_at: ..Time.current)
    end

    def process_grants(scope)
      scope.order(:id).limit(BATCH_SIZE).each do |grant|
        safely("grant", grant.id) do
          with_pair(grant.user_id, grant.team_app_id, wait: false) { yield grant.reload }
        end
      end
    end

    def start_expiration(grant)
      return unless grant.status == "active" && grant.expires_at <= Time.current

      AccessGrant.transaction { queue_revocation!(grant, kind: "timer") }
    end

    def warn_requester(grant)
      now = Time.current
      return unless grant.status == "active" && grant.warned_at.nil? &&
                    grant.warning_at <= now && now < grant.expires_at

      AccessGrant.transaction do
        grant.update!(warned_at: now)
        audit!("expiration_warning_sent", grant:)
        notify!("expiration_warning", grant:)
      end
    end

    def activate(grant)
      return unless grant.status == "activating"
      if (operation = emergency_operation_for(grant))
        queue_emergency_grant!(grant, operation)
        return
      end
      if grant.activation_attempted_at
        outcome = grant.audit_events.find_by(event_type: "activation_verification_read")&.data
        fail_activation(grant, :activation_interrupted, cleanup: !outcome&.fetch("rejected_write", false))
        return
      end

      require_current_authorization!
      target_app!(grant.team_app)
      member = @platform.member(grant.user.heroku_id)
      unless member
        fail_activation(grant, :requester_no_longer_on_team, cleanup: false)
        return
      end

      email = member.fetch(:email)
      request = grant.access_request
      snapshot = @platform.permissions(grant.team_app.heroku_id, grant.user.heroku_id, email)
      baseline = effective_permissions(snapshot, member)
      added = request.requested_permissions - baseline
      intended = baseline | added
      if (operation = emergency_operation_for(grant))
        queue_emergency_grant!(grant, operation)
        return
      end

      AccessGrant.transaction do
        grant.update!(baseline_permissions: baseline, permissions_added: added)
        audit!("activation_baseline_read", grant:, data: { permissions_before: baseline, permissions_added: added })
        if added.empty?
          grant.update!(status: "no_change", verified_permissions: baseline)
          request.update!(status: "fulfilled")
          audit!("request_fulfilled_without_change", grant:, data: { permissions_after: baseline })
          notify!("access_fulfilled", grant:)
        else
          grant.update!(activation_attempted_at: Time.current)
          audit!("activation_write_started", grant:, data: { intended_permissions: intended })
        end
      end
      return if added.empty?

      verification = write_and_verify(grant, email, snapshot, intended, operation: "activation")
      if verification.error&.category == :app_deleted
        close_deleted(grant)
        return
      end

      actual = verification.permissions
      if verification.error || (intended - actual).any?
        category = verification.error&.category || :verification_mismatch
        fail_activation(grant, category, cleanup: !verification.rejected_write?)
        return
      end

      AccessGrant.transaction do
        starts_at = Time.current
        expires_at = starts_at + request.approved_duration_seconds
        grant.update!(
          status: "active", starts_at:, expires_at:, warning_at: schedule_warning(starts_at, expires_at),
          verified_permissions: actual
        )
        audit!("grant_activated", grant:, data: { permissions_added: added, permissions_after: actual })
        notify!("access_activated", grant:)
      end
    rescue PlatformError => error
      report_authorization_failure(error)
      if error.category == :app_deleted
        close_deleted(grant)
      else
        fail_activation(grant, error.category, cleanup: grant.activation_attempted_at.present?)
      end
    end

    def fail_activation(grant, category, cleanup:)
      AccessGrant.transaction do
        grant.access_request.update!(status: "activation_failed")
        grant.update!(last_error: category.to_s)
        if cleanup
          queue_revocation!(grant, kind: "activation_failure")
        else
          grant.update!(status: "activation_failed")
        end
        audit!("activation_failed", grant:, data: { error_category: category, cleanup_queued: cleanup })
        notify!("activation_failed", grant:)
      end
    end

    def revoke(grant)
      return unless %w[revoking revocation_failed].include?(grant.status) && grant.retry_at <= Time.current

      AccessGrant.transaction do
        grant.update!(status: "revoking", revocation_attempts: grant.revocation_attempts + 1)
        audit!("revocation_attempted", grant:, data: { attempt: grant.revocation_attempts })
      end
      if grant.permissions_added.empty? && grant.starts_at.nil?
        finish_revocation(grant, before: [], after: [])
        return
      end

      target_app!(grant.team_app)
      member = @platform.member(grant.user.heroku_id)
      email = member&.fetch(:email) || grant.user.email
      snapshot = @platform.permissions(grant.team_app.heroku_id, grant.user.heroku_id, email)
      retained = snapshot.permissions - grant.permissions_added
      audit!("revocation_baseline_read", grant:, data: { permissions_before: snapshot.permissions, intended_permissions: retained })
      actual = snapshot.permissions
      if retained != actual
        verification = write_and_verify(grant, email, snapshot, retained, operation: "revocation")
        raise verification.read_error if verification.read_error
        actual = verification.permissions
      end
      if (actual & grant.permissions_added).any?
        error = verification&.write_error
        fail_revocation(grant, error&.category || :verification_mismatch, retry_after: error&.retry_after)
        return
      end

      missing_unrelated = retained - actual
      if missing_unrelated.any?
        audit!("revocation_other_permissions_changed", grant:, data: { missing_permissions: missing_unrelated })
      end
      finish_revocation(grant, before: snapshot.permissions, after: actual)
    rescue PlatformError => error
      report_authorization_failure(error)
      if error.category == :app_deleted
        close_deleted(grant)
      else
        fail_revocation(grant, error.category, retry_after: error.retry_after)
      end
    end

    def finish_revocation(grant, before:, after:)
      status, event = case grant.revocation_kind
      when "activation_failure" then %w[activation_failed activation_reconciled]
      when "timer" then %w[expired access_expired]
      else %w[revoked access_revoked]
      end

      AccessGrant.transaction do
        grant.update!(status:, revoked_at: Time.current, retry_at: nil, last_error: nil)
        audit!(event, grant:, data: { permissions_removed: (before - after) & grant.permissions_added, permissions_after: after })
        notify!(event, grant:) unless event == "activation_reconciled"
      end
    end

    def close_deleted(grant)
      AccessGrant.transaction do
        if grant.status == "activating"
          grant.access_request.update!(status: "activation_failed")
          notify!("activation_failed", grant:)
        end
        close_extensions!(grant, "The Heroku app was deleted.")
        grant.update!(status: "app_deleted", revoked_at: Time.current, retry_at: nil, last_error: nil)
        audit!("grant_closed_app_deleted", grant:, data: { platform_result: "app_deleted" })
        notify!("app_deleted", grant:)
      end
    end

    def fail_revocation(grant, category, retry_after: nil)
      delay = [5 * 2**[grant.revocation_attempts - 1, 6].min, 300].min
      delay = [delay, retry_after.to_i].max
      previous_error = grant.last_error if grant.revocation_attempts > 1

      AccessGrant.transaction do
        grant.update!(status: "revocation_failed", retry_at: Time.current + delay, last_error: category.to_s)
        audit!("revocation_failed", grant:, data: { error_category: category, attempt: grant.revocation_attempts })
        if previous_error != category.to_s || (grant.revocation_attempts % 10).zero?
          notify!("revocation_failed", grant:)
        end
      end
    end

    def write_and_verify(grant, email, snapshot, intended, operation:)
      app_id = grant.team_app.heroku_id
      user_id = grant.user.heroku_id
      write_error = nil
      read_error = nil
      begin
        @platform.write_permissions(app_id, user_id, email, intended, current: snapshot)
      rescue PlatformError => error
        write_error = error
      ensure
        begin
          actual = @platform.permissions(app_id, user_id, email).permissions
        rescue PlatformError => error
          read_error = error
        end
      end

      result = Verification.new(actual, write_error, read_error)
      audit!(
        "#{operation}_verification_read", grant:,
        data: {
          permissions_before: snapshot.permissions, intended_permissions: intended, permissions_after: actual,
          platform_result: read_error ? "verification_failed" : "permissions_read",
          write_error_category: write_error&.category, read_error_category: read_error&.category,
          rejected_write: !!result.rejected_write?
        }
      )
      [write_error, read_error].compact.each { |error| report_authorization_failure(error) }
      result
    end

    def deliver_notifications
      Notification.where(audience: "approvers", delivered_at: nil, next_attempt_at: ..Time.current)
                  .order(:next_attempt_at).limit(BATCH_SIZE).each do |notice|
        safely("notification", notice.id) do
          with_advisory_lock("notification:#{notice.id}", wait: false) do
            notice.reload
            @notifier.deliver!(notice) if notice.delivered_at.nil? && notice.next_attempt_at&.past?
          end
        end
      end
    end

    def reconcile_scope
      requests = AccessRequest.where(status: %w[pending approved]).where(id: (@scope_cursor + 1)..)
                              .where("status = 'pending' OR id IN (?)", AccessGrant.where(status: "active").select(:access_request_id))
                              .order(:id).limit(BATCH_SIZE).to_a
      @scope_cursor = requests.size == BATCH_SIZE ? requests.last.id : 0
      @next_reconciliation_at = Time.current + (@scope_cursor.zero? ? RECONCILIATION_INTERVAL : 2.seconds)

      requests.each do |request|
        safely("scope check", request.id) do
          with_pair(request.requester_id, request.team_app_id, wait: false) { reconcile_request(request.reload) }
        end
      end
    end

    def reconcile_request(request)
      return unless %w[pending approved].include?(request.status)

      reason = scope_problem(request)
      return unless reason

      AccessRequest.transaction do
        if request.status == "pending"
          cancel_request!(request, reason:)
        elsif request.kind == "access"
          grant = AccessGrant.find_by(access_request: request, status: "active")
          queue_revocation!(grant, kind: "scope_changed", reason:) if grant
        end
      end
    rescue PlatformError => error
      report_authorization_failure(error)
    end

    def scope_problem(request)
      target_app!(request.team_app)
      "The requester left the managed team." unless @platform.member(request.requester.heroku_id)
    rescue PlatformError => error
      case error.category
      when :app_deleted then "The Heroku app was deleted."
      when :unsafe_target then "The app can no longer be managed by AppPass."
      else raise
      end
    end

    def report_authorization_failure(error)
      return unless error.category == :unauthorized

      Inventory.record_failure(error)
      with_advisory_lock("authorization-alert", wait: false) do
        last_alert = SystemSetting.read("platform_authorization_alert_at")
        next if last_alert && Time.iso8601(last_alert) > 1.hour.ago

        Notification.transaction do
          SystemSetting.write!("platform_authorization_alert_at", Time.current.iso8601)
          audit!("platform_authorization_failed", data: { error_category: error.category })
          notify!("platform_authorization_failed")
        end
      end
    end

    def safely(resource, id)
      yield
    rescue StandardError => error
      Rails.logger.error("AppPass worker could not process #{resource} #{id} (#{error.class.name})")
    end
  end
end
