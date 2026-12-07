Rails.application.routes.draw do
  get "/healthz", to: "health#show"
  get "/login", to: "app_pass#login", as: :login
  post "/logout", to: "app_pass#logout", as: :logout
  post "/demo/login", to: "app_pass#demo_login", as: :demo_login unless Rails.env.production?

  root "app_pass#apps", as: :apps
  post "/apps/refresh", to: "app_pass#refresh_apps", as: :refresh_apps
  get "/apps/:app_id/request", to: "app_pass#new_request", as: :new_app_request
  post "/apps/:app_id/requests", to: "app_pass#create_request", as: :app_requests
  get "/my-access", to: "app_pass#my_access", as: :my_access
  get "/requests/:id", to: "app_pass#request_detail", as: :request
  post "/requests/:id/decision", to: "app_pass#decide_request", as: :decide_request
  post "/requests/:id/cancel", to: "app_pass#cancel_request", as: :cancel_request
  post "/grants/:id/extend", to: "app_pass#extend_grant", as: :extend_grant
  post "/grants/:id/revoke", to: "app_pass#revoke_grant", as: :revoke_grant
  post "/grants/:id/retry", to: "app_pass#retry_grant", as: :retry_grant

  get "/approvals", to: "app_pass#approvals", as: :approvals
  get "/audit", to: "app_pass#audit", as: :audit
  get "/settings", to: "app_pass#settings", as: :settings
  post "/settings/requests-enabled", to: "app_pass#set_requests_enabled", as: :requests_enabled
  post "/settings/revoke-all", to: "app_pass#revoke_all", as: :revoke_all
end
