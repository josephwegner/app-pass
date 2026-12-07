require "heroku/bouncer"
require "rack/protection/authenticity_token"

Rails.application.config.after_initialize { AppPass.config } unless Rails.env.test?

unless ENV.fetch("APPPASS_DEMO", Rails.env.production? ? "false" : "true") == "true" && !Rails.env.production?
  oauth_id = ENV.fetch("HEROKU_OAUTH_ID")
  oauth_secret = ENV.fetch("HEROKU_OAUTH_SECRET")
  bouncer_secret = ENV.fetch("HEROKU_BOUNCER_SECRET")
  session_secret = ENV.fetch("SESSION_SECRET")
  if [oauth_id, oauth_secret].any?(&:blank?) ||
      [bouncer_secret, session_secret].any? { |secret| secret.bytesize < 64 } ||
      [oauth_secret, bouncer_secret, session_secret].uniq.length != 3
    raise ArgumentError, "Configure separate OAuth, Bouncer, and session secrets"
  end

  # AppPass exposes its own CSRF-protected POST logout.
  legacy_logout_guard = Class.new do
    def initialize(app) = @app = app

    def call(env)
      if %w[/auth/logout /auth/sso-logout].include?(env["PATH_INFO"])
        return [404, { "content-type" => "text/plain" }, ["Not found"]]
      end
      @app.call(env)
    end
  end

  OmniAuth.config.full_host = AppPass.config.base_url
  Rails.application.config.secret_key_base = session_secret
  Rails.application.config.middleware.use legacy_logout_guard
  Rails.application.config.middleware.use Heroku::Bouncer,
    oauth: { id: oauth_id, secret: oauth_secret, scope: "identity" },
    secret: bouncer_secret, login_path: "/login",
    expose_user: true, expose_email: true, expose_token: false,
    skip: ->(env) { env["PATH_INFO"] == "/healthz" }

  # The configured Heroku origin is also the only expected callback host.
  if Rails.env.production?
    Heroku::Bouncer::Middleware.set :host_authorization,
      permitted_hosts: [URI(ENV.fetch("APPPASS_BASE_URL")).host]
  end
end
