require "digest"
require "securerandom"

module AppPass
  module Lifecycle
    EMERGENCY_STATUSES = %w[active activating].freeze

    private

    def with_pair(user_id, app_id, wait: true)
      with_advisory_lock("pair:#{user_id}:#{app_id}", wait: wait) { yield }
    end

    def with_advisory_lock(name, wait: true)
      key = Digest::SHA256.digest("apppass:#{name}").unpack1("q>")
      ApplicationRecord.connection_pool.with_connection do |connection|
        if wait
          connection.execute("SELECT pg_advisory_lock(#{key})")
        else
          acquired = ApplicationRecord.uncached { connection.select_value("SELECT pg_try_advisory_lock(#{key})") }
          next unless acquired
        end

        begin
          # A lock coordinates different processes; its holder must read current database state.
          ApplicationRecord.uncached { yield }
        ensure
          connection.execute("SELECT pg_advisory_unlock(#{key})")
        end
      end
    end

    def requests_enabled?
      SystemSetting.read("requests_enabled", @config.requests_enabled?) == true
    end

    def require_current_authorization!
      expires_at = @config.token_expires_at
      raise PlatformError.new(:unauthorized) if expires_at && expires_at <= Time.current
    end

    def target_app!(app)
      raise PlatformError.new(:unsafe_target) if app.protected? || @config.protected?(app.heroku_id)

      remote = @platform.app(app.heroku_id)
      raise PlatformError.new(:app_deleted) unless remote
      unless remote[:heroku_id] == app.heroku_id && remote[:team_id] == @platform.team!.fetch(:id)
        raise PlatformError.new(:unsafe_target)
      end

      remote
    end

    def effective_permissions(snapshot, member)
      return snapshot.permissions unless %w[admin owner].include?(member[:role])

      snapshot.permissions | ["view"] | AppPass::PERMISSIONS
    end

    def emergency_operation_for(grant)
      operation = SystemSetting.read("emergency_revocation")
      operation if operation && grant.id <= operation.fetch("cutoff_id")
    end

    def schedule_warning(starts_at, expires_at)
      duration = expires_at - starts_at
      expires_at - (duration < 900 ? duration / 2 : 900)
    end

    def close_extensions!(grant, reason)
      AccessRequest.where(parent_grant: grant, status: "pending").find_each do |request|
        cancel_request!(request, reason:)
      end
    end

    def cancel_request!(request, actor: nil, reason: nil)
      request.update!(status: "cancelled", decided_at: Time.current, decision_reason: reason)
      audit!("request_cancelled", request:, actor:, data: { decision_reason: reason })
      notify!("request_cancelled", request:)
    end

    def queue_revocation!(grant, kind:, actor: nil, reason: nil, operation_id: nil)
      grant.update!(status: "revoking", revocation_kind: kind, retry_at: Time.current)
      close_extensions!(grant, "The original grant is ending.")
      audit!("revocation_started", grant:, actor:, data: { kind:, revocation_reason: reason, operation_id: })
    end

    def audit!(event_type, request: nil, grant: nil, actor: nil, data: {})
      request ||= grant&.access_request
      app = request&.team_app
      details = if request
        {
          app: app.name,
          heroku_app_id: app.heroku_id,
          requester: request.requester.email,
          approver: request.approver&.email,
          permissions: request.requested_permissions,
          requested_duration_seconds: request.requested_duration_seconds,
          approved_duration_seconds: request.approved_duration_seconds,
          reason: request.reason,
          reference: request.reference,
          starts_at: grant&.starts_at,
          expires_at: grant&.expires_at,
          revoked_at: grant&.revoked_at
        }
      else
        {}
      end

      AuditEvent.create!(
        event_type:, actor:, access_request: request, access_grant: grant, team_app: app,
        correlation_id: request ? "request-#{request.id}" : SecureRandom.uuid,
        data: details.merge(actor_email: actor&.email).merge(data).compact
      )
    end

    def notify!(event_type, request: nil, grant: nil)
      @notifier.enqueue!(event_type, request:, grant:)
    end
  end
end
