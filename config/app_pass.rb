require "time"
require "uri"

module AppPass
  PERMISSIONS = %w[deploy operate manage].freeze
  DEFAULT_DURATIONS = [1800, 3600, 7200, 14_400].freeze

  class Configuration
    DEMO_REQUESTER = "requester@example.test"
    DEMO_APPROVER = "approver@example.test"

    attr_reader :team, :protected_app_id, :runtime_app_id, :team_auth_token, :token_expires_at,
      :approver_emails, :admin_emails, :allowed_durations, :base_url, :slack_webhook_url, :slack_channel,
      :support_url

    def initialize(env, production:)
      @demo = env.fetch("APPPASS_DEMO", production ? "false" : "true") == "true"
      raise ArgumentError, "APPPASS_DEMO is unavailable on Heroku" if @demo && (production || env["DYNO"].present?)

      @team = setting(env, "HEROKU_TEAM", default: "joew-test")
      @protected_app_id = demo? ? DemoPlatform::PROTECTED_APP_ID : required(env, "APPPASS_HEROKU_APP_ID")
      @runtime_app_id = env["HEROKU_APP_ID"].presence
      @team_auth_token = required(env, "HEROKU_TEAM_AUTH_TOKEN") unless demo?
      @token_expires_at = Time.iso8601(env["HEROKU_TEAM_AUTH_EXPIRES_AT"]) if env["HEROKU_TEAM_AUTH_EXPIRES_AT"].present?
      @approver_emails = emails(setting(env, "APPROVER_EMAILS", default: DEMO_APPROVER))
      @admin_emails = env["ADMIN_EMAILS"].present? ? emails(env.fetch("ADMIN_EMAILS")) : @approver_emails
      @allowed_durations = durations(env["ALLOWED_DURATIONS"])
      @allowed_durations = ([180] + @allowed_durations).uniq.freeze if env.fetch("ENABLE_DEMO_DURATION", demo?.to_s) == "true"
      @base_url = origin(setting(env, "APPPASS_BASE_URL", default: "http://localhost:3000"), production:)
      @slack_webhook_url = env["SLACK_WEBHOOK_URL"].presence unless demo?
      @slack_channel = env["SLACK_APPROVAL_CHANNEL"].presence
      @support_url = env.fetch("SUPPORT_URL", "https://devcenter.heroku.com/articles/app-permissions")
      validate_support_url!
      @requests_enabled = env.fetch("REQUESTS_ENABLED", "true") == "true"
      freeze
    end

    def demo? = @demo
    def requests_enabled? = @requests_enabled

    def protected?(heroku_id)
      [protected_app_id, runtime_app_id].compact.any? { |id| id.casecmp?(heroku_id.to_s) }
    end

    private

    def setting(env, key, default:)
      demo? ? env[key].presence || default : required(env, key)
    end

    def required(env, key)
      env[key].presence || raise(ArgumentError, "#{key} is required")
    end

    def emails(value)
      result = value.split(",").map { |item| item.strip.downcase }.uniq
      unless result.any? && result.all? { |email| email.match?(/\A[^\s<>,@]+@[^\s<>,@]+\z/) }
        raise ArgumentError, "APPROVER_EMAILS and ADMIN_EMAILS must contain valid email addresses"
      end
      result.freeze
    end

    def durations(value)
      return DEFAULT_DURATIONS if value.blank?

      result = value.split(",").map do |item|
        match = /\A([1-9]\d*)([mh])\z/.match(item.strip)
        raise ArgumentError, "ALLOWED_DURATIONS must contain minutes or hours" unless match
        match[1].to_i * (match[2] == "h" ? 3600 : 60)
      end
      unless result.any? && result.all? { |seconds| seconds.between?(60, 14_400) }
        raise ArgumentError, "ALLOWED_DURATIONS must be between 1 minute and 4 hours"
      end
      result.uniq.sort.freeze
    end

    def origin(value, production:)
      uri = URI.parse(value)
      valid = uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil? &&
        uri.query.nil? && uri.fragment.nil? && ["", "/"].include?(uri.path)
      raise ArgumentError, "APPPASS_BASE_URL must be an origin" unless valid && (!production || uri.scheme == "https")
      uri.origin
    end

    def validate_support_url!
      uri = URI.parse(@support_url)
      raise ArgumentError, "SUPPORT_URL must use HTTPS" unless uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil?
    end
  end

  def self.config
    @config ||= Configuration.new(ENV, production: Rails.env.production?)
  end

  def self.platform
    config.demo? ? DemoPlatform.new : Heroku.new
  end

  def self.slack
    Slack.new
  end
end
