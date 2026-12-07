module AppPass
  class Notifier
    APPROVER_EVENTS = %w[
      request_submitted extension_requested access_activated access_fulfilled activation_failed revocation_failed
      emergency_revocation_started platform_authorization_failed
    ].freeze
    TITLES = {
      "request_submitted" => "Heroku access requested",
      "request_cancelled" => "Access request cancelled",
      "request_denied" => "Access request denied",
      "request_approved" => "Access request approved",
      "access_activated" => "Temporary access activated",
      "access_fulfilled" => "You already have the requested access",
      "activation_failed" => "Temporary access activation failed",
      "expiration_warning" => "Temporary access expires soon",
      "extension_requested" => "Heroku access extension requested",
      "extension_approved" => "Access extension approved",
      "extension_denied" => "Access extension denied",
      "access_revoked" => "Temporary access revoked",
      "access_expired" => "Temporary access expired",
      "app_deleted" => "Grant closed because the Heroku app was deleted",
      "revocation_failed" => "Revocation could not be verified. The user may still have access.",
      "emergency_revocation_started" => "Emergency revocation started",
      "platform_authorization_failed" => "Heroku team authorization failed. Activation and revocation need attention."
    }.freeze

    def initialize(config: AppPass.config, slack: AppPass.slack)
      @config = config
      @slack = slack
    end

    def enqueue!(event_type, request: nil, grant: nil)
      request ||= grant&.access_request
      if request
        Notification.create!(
          audience: "requester", recipient_id: request.requester_id, event_type:,
          access_request_id: request.id, access_grant_id: grant&.id,
          text: requester_text(event_type, request, grant), delivered_at: Time.current
        )
      end
      return unless APPROVER_EVENTS.include?(event_type)

      Notification.create!(
        audience: "approvers", event_type:, access_request_id: request&.id, access_grant_id: grant&.id,
        text: approver_text(event_type, request), next_attempt_at: (Time.current if webhook_configured?)
      )
    end

    def deliver!(notification)
      return unless webhook_configured?

      @slack.deliver(notification.text)
      Notification.transaction do
        notification.update!(
          delivered_at: Time.current, next_attempt_at: nil, last_error: nil, attempts: notification.attempts + 1
        )
        SystemSetting.write!("slack_health", { status: "healthy", at: Time.current.iso8601 })
      end
    rescue Slack::Error
      attempts = notification.attempts + 1
      Notification.transaction do
        notification.update!(
          next_attempt_at: Time.current + [5 * 2**[attempts - 1, 8].min, 900].min,
          last_error: "delivery_failed", attempts:
        )
        SystemSetting.write!("slack_health", { status: "degraded", at: Time.current.iso8601 })
      end
    end

    private

    def webhook_configured?
      @config.slack_webhook_url.present?
    end

    def requester_text(event_type, request, grant)
      title = TITLES.fetch(event_type)
      app = request.team_app.name
      details = case event_type
      when "request_denied", "extension_denied", "request_cancelled"
        request.decision_reason
      when "access_activated", "extension_approved", "expiration_warning"
        "#{grant.permissions_added.map(&:capitalize).join(', ')} through #{grant.expires_at.utc.iso8601}."
      end
      [title, app, details].compact.join(" — ")
    end

    def approver_text(event_type, request)
      title = event_type == "access_fulfilled" ? "Requester already has the requested access" : TITLES.fetch(event_type)
      lines = ["*#{title}*"]
      return lines.first unless request

      lines << "#{escape(request.requester.name.presence || request.requester.email)} · `#{escape(request.team_app.name)}`"
      if %w[request_submitted extension_requested].include?(event_type)
        lines << "*Permissions* #{request.requested_permissions.map(&:capitalize).join(', ')}"
        lines << "*Duration* #{duration_text(request.requested_duration_seconds)}"
        lines << "*Reason* #{escape(request.reason)}"
        lines << "*Reference* #{escape(request.reference)}" if request.reference.present?
      end
      lines << "<#{@config.base_url}/requests/#{request.id}|Review request>"
      lines.join("\n")
    end

    def escape(text)
      text.to_s
          .gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
          .tr("`*_~", "ˋ∗＿～")
    end

    def duration_text(seconds)
      hours, remainder = seconds.divmod(3600)
      minutes, seconds = remainder.divmod(60)
      parts = []
      parts << "#{hours}h" if hours.positive?
      parts << "#{minutes}m" if minutes.positive?
      parts << "#{seconds}s" if seconds.positive?
      parts.join(" ")
    end
  end
end
