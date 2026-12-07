require_relative "boot"
require "rails"
require "active_support/core_ext/numeric/time"
require "active_record/railtie"
require "action_controller/railtie"
require "action_view/railtie"
require "rails/test_unit/railtie"

Bundler.require(*Rails.groups)
require_relative "app_pass"
require_relative "../lib/app_pass/favicon"

module AppPass
  class Application < Rails::Application
    config.load_defaults 8.1
    config.api_only = false
    config.session_store :cookie_store, key: "_apppass_session", secure: Rails.env.production?,
      httponly: true, same_site: :lax, expire_after: 8.hours
    config.middleware.insert_before ActionDispatch::Session::CookieStore, AppPass::Favicon
    config.filter_parameters += %i[secret token password authorization cookie code state authenticity_token webhook reason reference]
    config.action_dispatch.default_headers.merge!(
      "Referrer-Policy" => "same-origin",
      "Permissions-Policy" => "camera=(), microphone=(), geolocation=()"
    )
    config.content_security_policy do |policy|
      policy.default_src :self
      policy.object_src :none
      policy.base_uri :none
      policy.frame_ancestors :none
      policy.form_action :self, "https://id.heroku.com"
    end
    config.active_record.schema_format = :sql
    config.active_record.dump_schema_after_migration = false
  end
end
