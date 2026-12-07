Rails.application.configure do
  config.enable_reloading = true
  config.eager_load = false
  config.consider_all_requests_local = true
  config.hosts = %w[localhost 127.0.0.1]
end
