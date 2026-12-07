module AppPass
  class Workflow
    include Lifecycle

    class Error < StandardError; end

    def initialize(platform: AppPass.platform, config: AppPass.config, notifier: Notifier.new)
      @platform = platform
      @config = config
      @notifier = notifier
    end

    def submit!(actor:, app:, permissions:, duration:, reason:, reference: nil)
      requested = validated_permissions(permissions)
      seconds = request_duration(duration)
      reason = plain_text(reason, min: 20, max: 500, label: "Reason")
      reference = optional_reference(reference)
      member = require_membership!(actor)

      with_pair(actor.id, app.id) do
        ensure_requests_enabled!
        ensure_slot_available!(actor, app)
        target_app!(app)
        snapshot = @platform.permissions(app.heroku_id, actor.heroku_id, actor.email)
        current = effective_permissions(snapshot, member)
        missing = requested - current
        raise Error, "You already have the selected permissions." if missing.empty?

        with_advisory_lock("request-settings") do
          ensure_requests_enabled!
          AccessRequest.transaction do
            request = AccessRequest.create!(
              requester: actor, team_app: app, kind: "access", status: "pending",
              requested_permissions: missing, requested_duration_seconds: seconds, reason:, reference:
            )
            audit!("request_submitted", request:, actor:, data: { permissions_before: current })
            notify!("request_submitted", request:)
            request
          end
        end
      end
    end

    def extend!(actor:, grant:, duration:, reason:, reference: nil)
      raise Error, "You can only extend your own grant." unless actor.id == grant.user_id

      seconds = request_duration(duration)
      reason = plain_text(reason, min: 20, max: 500, label: "Reason")
      reference = optional_reference(reference)
      require_membership!(actor)

      with_pair(grant.user_id, grant.team_app_id) do
        grant.reload
        ensure_extendible!(grant)
        target_app!(grant.team_app)
        raise Error, "An extension is already pending." if AccessRequest.exists?(parent_grant: grant, status: "pending")

        with_advisory_lock("request-settings") do
          ensure_requests_enabled!
          AccessRequest.transaction do
            ensure_extendible!(grant)
            request = AccessRequest.create!(
              requester: actor, team_app: grant.team_app, parent_grant: grant, kind: "extension",
              status: "pending", requested_permissions: grant.permissions_added,
              requested_duration_seconds: seconds, reason:, reference:
            )
            audit!("extension_requested", request:, grant:, actor:)
            notify!("extension_requested", request:, grant:)
            request
          end
        end
      end
    end

    def decide!(actor:, request:, decision:, duration: nil, reason: nil, acknowledge_manage: false)
      raise Error, "Approver access is required." unless actor.approver?
      raise Error, "You cannot decide your own request." if actor.id == request.requester_id
      raise Error, "Choose approve or deny." unless %w[approve deny].include?(decision.to_s)

      with_pair(request.requester_id, request.team_app_id) do
        require_membership!(actor)
        request.reload
        ensure_pending!(request)
        if decision.to_s == "deny"
          deny!(request, actor, reason)
        else
          approve!(request, actor, duration, acknowledge_manage)
        end
        request
      end
    end

    def cancel!(actor:, request:)
      unless actor.id == request.requester_id || actor.admin?
        raise Error, "Only the requester or an administrator can cancel this request."
      end

      with_pair(request.requester_id, request.team_app_id) do
        request.reload
        ensure_pending!(request)
        AccessRequest.transaction { cancel_request!(request, actor:) }
        request
      end
    end

    def revoke!(actor:, grant:, reason: nil)
      own_grant = actor.id == grant.user_id
      unless own_grant || actor.approver? || actor.admin?
        raise Error, "You cannot revoke this grant."
      end
      reason = plain_text(reason, min: 1, max: 500, label: "Revocation reason") unless own_grant

      with_pair(grant.user_id, grant.team_app_id) do
        grant.reload
        raise Error, "This grant is no longer active." unless grant.status == "active"

        AccessGrant.transaction do
          kind = grant.expires_at <= Time.current ? "timer" : (own_grant ? "requester" : "administrator")
          queue_revocation!(grant, kind:, actor:, reason:)
        end
        grant
      end
    end

    def retry!(actor:, grant:)
      raise Error, "Approver access is required." unless actor.approver? || actor.admin?

      with_pair(grant.user_id, grant.team_app_id) do
        grant.reload
        raise Error, "Only failed revocations can be retried." unless grant.status == "revocation_failed"

        AccessGrant.transaction do
          grant.update!(status: "revoking", retry_at: Time.current)
          audit!("revocation_retry_requested", grant:, actor:)
        end
        grant
      end
    end

    def revoke_all!(actor:, confirmation:)
      require_admin!(actor)
      raise Error, "Type REVOKE ALL ACCESS to confirm." unless confirmation == "REVOKE ALL ACCESS"

      with_advisory_lock("emergency-revocation") do
        AccessGrant.transaction do
          active = AccessGrant.where(status: EMERGENCY_STATUSES)
          operation = {
            "id" => SecureRandom.uuid,
            "actor_id" => actor.id,
            "cutoff_id" => active.maximum(:id).to_i
          }
          count = active.count
          SystemSetting.write!("emergency_revocation", operation)
          audit!("emergency_revocation_started", actor:, data: { operation_id: operation.fetch("id"), grant_count: count })
          notify!("emergency_revocation_started")
          count
        end
      end
    end

    def set_requests_enabled!(actor:, enabled:)
      require_admin!(actor)
      raise Error, "Invalid request setting." unless [true, false].include?(enabled)

      with_advisory_lock("request-settings") do
        SystemSetting.transaction do
          SystemSetting.write!("requests_enabled", enabled)
          audit!("requests_setting_changed", actor:, data: { enabled: })
        end
      end
      enabled
    end

    private

    def approve!(request, actor, duration, acknowledgement)
      require_current_authorization!
      seconds = approval_duration(duration, request.requested_duration_seconds)
      if request.requested_permissions.include?("manage") && acknowledgement != true
        raise Error, "Acknowledge the manage-access warning before approving."
      end

      validated_permissions(request.requested_permissions)
      require_membership!(request.requester)
      target_app!(request.team_app)
      expires_at = nil

      with_advisory_lock("emergency-revocation") do
        AccessRequest.transaction do
          request.lock!
          ensure_pending!(request)
          if request.kind == "extension"
            grant = request.parent_grant
            ensure_extendible!(grant)
            unless request.requested_permissions.sort == grant.permissions_added.sort
              raise Error, "The grant permissions changed. Submit a new extension."
            end
            expires_at = grant.expires_at + seconds
            grant.update!(expires_at:, warning_at: schedule_warning(grant.starts_at, expires_at), warned_at: nil)
          else
            if AccessGrant.exists?(user_id: request.requester_id, team_app_id: request.team_app_id, status: AccessGrant::OPEN_STATUSES)
              raise Error, "Access is already active or being changed for this app."
            end
            grant = AccessGrant.create!(access_request: request, user: request.requester, team_app: request.team_app, status: "activating")
          end

          request.update!(status: "approved", approver: actor, decided_at: Time.current, approved_duration_seconds: seconds)
          event = request.kind == "extension" ? "extension_approved" : "request_approved"
          audit!(event, request:, grant:, actor:, data: { manage_acknowledged: acknowledgement == true, expires_at: })
          notify!(event, request:, grant:)
        end
      end
    end

    def deny!(request, actor, reason)
      explanation = plain_text(reason, min: 1, max: 500, label: "Denial reason")
      AccessRequest.transaction do
        request.lock!
        ensure_pending!(request)
        request.update!(status: "denied", approver: actor, decided_at: Time.current, decision_reason: explanation)
        event = request.kind == "extension" ? "extension_denied" : "request_denied"
        audit!(event, request:, actor:, data: { decision_reason: explanation })
        notify!(event, request:)
      end
    end

    def require_membership!(actor)
      member = @platform.member(actor.heroku_id)
      unless member && member.fetch(:email).casecmp?(actor.email)
        raise Error, "This account is no longer a verified member of the managed team."
      end
      member
    end

    def require_admin!(actor)
      raise Error, "Administrator access is required." unless actor.admin?
    end

    def ensure_slot_available!(actor, app)
      if AccessRequest.exists?(requester: actor, team_app: app, kind: "access", status: "pending") ||
         AccessGrant.exists?(user: actor, team_app: app, status: AccessGrant::OPEN_STATUSES)
        raise Error, "You already have a pending request or open grant for this app."
      end
    end

    def ensure_requests_enabled!
      raise Error, "New access requests are paused." unless requests_enabled?
    end

    def ensure_pending!(request)
      raise Error, "This request is no longer pending." unless request.status == "pending"
    end

    def ensure_extendible!(grant)
      unless grant.status == "active" && grant.expires_at > Time.current && !emergency_operation_for(grant)
        raise Error, "The grant must still be active to extend it."
      end
    end

    def validated_permissions(permissions)
      unless permissions.is_a?(Array) && permissions.any? && (permissions - PERMISSIONS).empty?
        raise Error, "Choose at least one available permission."
      end
      PERMISSIONS & permissions
    end

    def request_duration(duration)
      seconds = integer_duration(duration)
      unless @config.allowed_durations.include?(seconds)
        raise Error, "Choose one of the available durations."
      end
      seconds
    end

    def approval_duration(duration, maximum)
      seconds = duration.blank? ? maximum : integer_duration(duration)
      unless seconds && seconds.positive? && seconds <= maximum
        raise Error, "The approved duration must be positive and no longer than requested."
      end
      seconds
    end

    def integer_duration(value)
      return value if value.is_a?(Integer)

      Integer(value, 10, exception: false) if value.is_a?(String)
    end

    def plain_text(value, min:, max:, label:)
      text = value.strip if value.is_a?(String)
      unless text && text.length.between?(min, max) && !text.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/)
        raise Error, "#{label} must contain #{min}–#{max} characters of plain text."
      end

      redact_credentials(text)
    end

    def redact_credentials(text)
      configured = [
        @config.team_auth_token, @config.slack_webhook_url, ENV["HEROKU_OAUTH_SECRET"],
        ENV["HEROKU_BOUNCER_SECRET"], ENV["SESSION_SECRET"]
      ]
      configured.compact.each do |secret|
        text = text.gsub(secret, "[redacted]") if secret.length >= 12
      end
      text.gsub(/\b(?:HRKU-|xox[baprs]-)[A-Za-z0-9_-]{15,}\b/, "[redacted]")
    end

    def optional_reference(value)
      plain_text(value, min: 1, max: 120, label: "Reference") if value.present?
    end
  end
end
