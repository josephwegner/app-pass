Rails.application.configure do
  config.enable_reloading = false
  config.eager_load = true
  config.consider_all_requests_local = false
  config.public_file_server.enabled = true
  config.assume_ssl = true
  config.force_ssl = true
  config.log_level = :info
  config.logger = ActiveSupport::TaggedLogging.logger($stdout)
  config.hosts = [URI(ENV.fetch("APPPASS_BASE_URL")).host]
  config.host_authorization = { exclude: ->(request) { request.path == "/healthz" } }
  config.secret_key_base = ENV.fetch("SESSION_SECRET")
end
