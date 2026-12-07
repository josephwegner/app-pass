require "test_helper"

class AppPassTest < ActionDispatch::IntegrationTest
  test "anonymous sessions cannot enter AppPass and use the health endpoint" do
    get apps_path
    assert_redirected_to login_path
    get approvals_path
    assert_redirected_to login_path
    get request_path(99)
    assert_redirected_to login_path
    get "/healthz"
    assert_response :success
  end

  test "favicon fetches use the public icon and an old sign-in redirect returns to Apps" do
    get "/favicon.ico", headers: { "Sec-Fetch-Dest" => "image", "Accept" => "image/*" }
    assert_redirected_to "/app-pass/favicon.svg"
    assert_nil response.headers["Set-Cookie"]

    get "/favicon.ico", headers: { "Sec-Fetch-Dest" => "document", "Accept" => "text/html" }
    assert_redirected_to apps_path
    assert_nil response.headers["Set-Cookie"]
  end

  test "requesters can search the managed inventory but cannot select the protected app or see admin data" do
    sign_in("requester")
    get apps_path(q: "jit-demo")
    assert_response :success
    assert_includes response.body, "jit-demo-production"
    refute_includes response.body, "checkout-api"
    protected_app = TeamApp.find_by!(heroku_id: AppPass::DemoPlatform::PROTECTED_APP_ID)
    get new_app_request_path(protected_app)
    assert_response :not_found
    assert_no_difference("AccessRequest.count") do
      post_with_csrf app_requests_path(protected_app), params: valid_request
    end
    get approvals_path
    assert_response :forbidden
    get audit_path
    assert_response :forbidden
    get settings_path
    assert_response :forbidden
  end

  test "a requester sees only their own requests and cannot decide one" do
    sign_in("approver")
    post_with_csrf app_requests_path(test_app), params: valid_request
    item = AccessRequest.last
    assert_redirected_to request_path(item)
    post_with_csrf decide_request_path(item), params: { decision: "approve" }
    assert_equal "pending", item.reload.status

    sign_in("requester")
    get request_path(item)
    assert_response :not_found
    post_with_csrf decide_request_path(item), params: { decision: "approve" }
    assert_response :forbidden
    post_with_csrf cancel_request_path(item)
    assert_response :not_found
    assert_equal "pending", item.reload.status
  end

  test "a request POST without a valid CSRF token leaves no record" do
    sign_in("requester")
    assert_no_difference("AccessRequest.count") do
      assert_raises(ActionController::InvalidAuthenticityToken) do
        post app_requests_path(test_app), params: valid_request
      end
    end
  end

  test "PostgreSQL rejects edits to recorded audit events" do
    event = AuditEvent.create!(event_type: "append_only_check", correlation_id: "test")
    assert_raises(ActiveRecord::StatementInvalid) do
      AuditEvent.transaction(requires_new: true) do
        AuditEvent.where(id: event.id).update_all(event_type: "changed")
      end
    end
    assert_equal "append_only_check", event.reload.event_type
  end

  test "authorized request approval produces a searchable audit timeline" do
    sign_in("requester")
    post_with_csrf app_requests_path(test_app), params: valid_request
    item = AccessRequest.last
    assert_redirected_to request_path(item)

    sign_in("approver")
    get request_path(item)
    assert_response :success
    post_with_csrf decide_request_path(item), params: { decision: "approve", duration: "180" }
    assert_redirected_to request_path(item)
    assert_equal "approved", item.reload.status

    get audit_path(approver: "approver@example.test", user: "requester@example.test", app: "jit",
      permission: "deploy", reference: "DEMO-HTTP", status: "approved")
    assert_response :success
    assert_includes response.body, "DEMO-HTTP"
  end

  private

  def valid_request
    { permissions: %w[deploy operate], duration: "180", reason: "Investigating failed checkout requests in our demo.", reference: "DEMO-HTTP" }
  end

  def test_app = TeamApp.find_by!(heroku_id: AppPass::DemoPlatform::TEST_APP_ID)

  def post_with_csrf(path, params: {})
    post path, params:, headers: { "X-CSRF-Token" => @csrf_token }
  end

  def fetch_csrf_token
    @csrf_token = Nokogiri::HTML(response.body).at_css('meta[name="csrf-token"]')["content"]
  end

  def sign_in(role)
    get login_path
    fetch_csrf_token
    post_with_csrf demo_login_path, params: { role: }
    assert_redirected_to apps_path
    follow_redirect!
    assert_response :success
    fetch_csrf_token
  end
end
