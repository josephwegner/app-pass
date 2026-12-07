require "test_helper"

class WorkflowTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  class FakePlatform
    Snapshot = Data.define(:permissions)

    attr_reader :reads, :writes
    attr_accessor :permissions_state, :write_hook, :fail_next_read, :deleted, :transferred, :members

    def initialize
      @permissions_state = ["view", "deploy"]
      @members = {}
      @reads = 0
      @writes = 0
    end

    def team! = { id: "team-test", name: "test-team" }
    def member(id) = members[id]

    def app(id)
      { heroku_id: id, team_id: transferred ? "other-team" : "team-test" } unless deleted
    end

    def permissions(*)
      @reads += 1
      if fail_next_read
        self.fail_next_read = false
        raise AppPass::PlatformError.new(:unavailable)
      end
      Snapshot.new(permissions_state.dup)
    end

    def write_permissions(_app, _user, _email, permissions, current:)
      @writes += 1
      if write_hook
        write_hook.call(permissions)
      else
        self.permissions_state = permissions
      end
    end
  end

  class FakeSlack
    attr_reader :deliveries

    def initialize
      @deliveries = []
    end

    def deliver(text)
      deliveries << text
      raise AppPass::Slack::Error, "rejected" if deliveries.one?

      true
    end
  end

  setup do
    @platform = FakePlatform.new
    @config = AppPass.config
    @requester = create_user("requester-workflow@example.test")
    @approver = create_user(@config.approver_emails.first)
    @app = TeamApp.create!(heroku_id: SecureRandom.uuid, name: "checkout", last_synced_at: Time.current)
    @workflow = AppPass::Workflow.new(platform: @platform)
    @worker = AppPass::Worker.new(platform: @platform)
  end

  test "approval queues access then verifies both activation and expiration" do
    request = submit(permissions: %w[deploy operate])
    assert_equal ["operate"], request.requested_permissions
    grant = approve(request)
    assert_equal "activating", grant.status
    assert_nil grant.starts_at

    @platform.write_hook = lambda do |permissions|
      assert_nil grant.reload.starts_at, "The access timer must wait for the verification read"
      @platform.permissions_state = permissions
    end
    reads_before = @platform.reads
    @worker.tick
    grant.reload

    assert_equal 2, @platform.reads - reads_before
    assert_equal %w[view deploy operate], @platform.permissions_state
    assert_equal "active", grant.status
    assert_equal ["operate"], grant.permissions_added
    assert_equal 180, (grant.expires_at - grant.starts_at).round

    @platform.write_hook = nil
    @platform.permissions_state += ["manage"]
    travel_to(grant.warning_at + 1.second) { @worker.tick }
    assert grant.reload.warned_at
    assert Notification.exists?(event_type: "expiration_warning", recipient: @requester)

    travel_to(grant.expires_at + 1.second) do
      reads_before = @platform.reads
      @worker.tick
      assert_equal 2, @platform.reads - reads_before
      assert_equal "expired", grant.reload.status
    end
    assert_equal %w[view deploy manage], @platform.permissions_state
    assert_equal %w[view deploy operate], grant.verified_permissions
    assert AuditEvent.exists?(access_grant: grant, event_type: "access_expired")
  end

  test "verification failure removes possible additions without ever activating access" do
    grant = approve(submit)
    @platform.write_hook = lambda do |permissions|
      @platform.permissions_state = permissions
      @platform.fail_next_read = true
      @platform.write_hook = nil
    end

    @worker.tick
    assert_equal "activation_failed", grant.access_request.reload.status
    assert_equal "revoking", grant.reload.status
    assert_nil grant.starts_at
    @worker.tick

    assert_equal "activation_failed", grant.reload.status
    assert_equal %w[view deploy], @platform.permissions_state
    assert AuditEvent.exists?(access_grant: grant, event_type: "activation_reconciled")
  end

  test "a rejected collaborator update preserves out-of-band permissions" do
    grant = approve(submit)
    @platform.write_hook = lambda do |permissions|
      @platform.permissions_state = permissions
      raise AppPass::PlatformError.new(:conflict)
    end

    @worker.tick
    @worker.tick
    assert_equal "activation_failed", grant.reload.status
    assert_equal %w[view deploy operate], @platform.permissions_state
    assert_equal 1, @platform.writes
    assert_equal true, AuditEvent.find_by!(access_grant: grant, event_type: "activation_verification_read").data.fetch("rejected_write")
  end

  test "an interrupted activation reconciles its persisted permission delta" do
    grant = approve(submit)
    grant.update!(baseline_permissions: %w[view deploy], permissions_added: ["operate"], activation_attempted_at: Time.current)
    @platform.permissions_state += ["operate"]

    @worker.tick
    @worker.tick
    assert_equal "activation_failed", grant.reload.status
    assert_nil grant.starts_at
    assert_equal %w[view deploy], @platform.permissions_state
  end

  test "configured authorization expiry blocks activation while leases still revoke" do
    grant = approve(submit)
    @worker.tick
    expired_config = @config.dup
    expired_config.instance_variable_set(:@token_expires_at, 1.second.ago)
    restricted_workflow = AppPass::Workflow.new(platform: @platform, config: expired_config)
    restricted_worker = AppPass::Worker.new(platform: @platform, config: expired_config)

    travel_to(grant.reload.expires_at + 1.second) { restricted_worker.tick }
    assert_equal "expired", grant.reload.status

    pending = submit
    error = assert_raises(AppPass::PlatformError) do
      restricted_workflow.decide!(actor: @approver, request: pending, decision: "approve")
    end
    assert_equal :unauthorized, error.category
    assert_equal "pending", pending.reload.status

    queued = approve(pending)
    restricted_worker.tick
    assert_equal "activation_failed", queued.reload.status
    assert_equal "unauthorized", queued.last_error
    assert_equal %w[view deploy], @platform.permissions_state
  end

  test "failed revocation remains open until a retry verifies removal" do
    grant = approve(submit)
    @worker.tick
    @platform.write_hook = ->(*) { raise AppPass::PlatformError.new(:unavailable) }

    travel_to(grant.reload.expires_at + 1.second) do
      @worker.tick
      assert_equal "revocation_failed", grant.reload.status
      assert_equal "unavailable", grant.last_error
      assert_equal true, @platform.permissions_state.include?("operate")
      assert Notification.exists?(event_type: "revocation_failed", access_grant: grant)

      @platform.write_hook = nil
      @workflow.retry!(actor: @approver, grant:)
      @worker.tick
    end

    assert_equal "expired", grant.reload.status
    assert_equal %w[view deploy], @platform.permissions_state
  end

  test "a confirmed deleted app closes the grant without a permission write" do
    grant = approve(submit)
    @worker.tick
    @platform.deleted = true
    writes_before = @platform.writes

    travel_to(grant.reload.expires_at + 1.second) { @worker.tick }

    assert_equal "app_deleted", grant.reload.status
    assert_equal writes_before, @platform.writes
  end

  test "a transferred app is visible for review and receives no permission write" do
    grant = approve(submit)
    @worker.tick
    @platform.transferred = true
    writes_before = @platform.writes

    travel_to(grant.reload.expires_at + 1.second) { @worker.tick }

    assert_equal "revocation_failed", grant.reload.status
    assert_equal "unsafe_target", grant.last_error
    assert_equal writes_before, @platform.writes
  end

  test "implicit admin permissions need no temporary collaborator changes" do
    request = submit
    grant = approve(request)
    @platform.members[@requester.heroku_id][:role] = "admin"

    @worker.tick

    assert_equal "fulfilled", request.reload.status
    assert_equal "no_change", grant.reload.status
    assert_equal 0, @platform.writes
    assert_raises(AppPass::Workflow::Error) { submit(permissions: ["manage"]) }
  end

  test "request ownership, duplicate protection, and manage acknowledgement are enforced" do
    request = submit(permissions: ["manage"])
    assert_raises(AppPass::Workflow::Error) { submit }
    assert_raises(AppPass::Workflow::Error) do
      @workflow.decide!(actor: @requester, request:, decision: "approve", acknowledge_manage: true)
    end
    assert_raises(AppPass::Workflow::Error) { approve(request) }
    grant = approve(request, acknowledge_manage: true)

    assert_equal "activating", grant.status
    assert_raises(AppPass::Workflow::Error) { approve(request, acknowledge_manage: true) }
    assert_equal 1, AccessGrant.where(access_request: request).count
  end

  test "extension approval keeps the original permissions and cancel-on-expiry still applies" do
    grant = approve(submit)
    @worker.tick
    expires_at = grant.reload.expires_at
    extension = submit_extension(grant)
    assert_equal expires_at, grant.reload.expires_at
    @workflow.decide!(actor: @approver, request: extension, decision: "approve", duration: 60)
    assert_equal expires_at + 60, grant.reload.expires_at
    assert_equal ["operate"], grant.permissions_added

    pending_extension = submit_extension(grant)
    travel_to(grant.expires_at + 1.second) { @worker.tick }
    assert_equal "cancelled", pending_extension.reload.status
    assert_equal "expired", grant.reload.status
  end

  test "emergency revocation survives a fresh worker and stops pending activation" do
    admin = create_user(@config.admin_emails.first)
    grant = approve(submit)
    assert_equal 1, @workflow.revoke_all!(actor: admin, confirmation: "REVOKE ALL ACCESS")
    assert_equal "activating", grant.reload.status
    assert_equal grant.id, SystemSetting.read("emergency_revocation").fetch("cutoff_id")

    AppPass::Worker.new(platform: @platform).tick

    assert_equal "activation_failed", grant.reload.status
    assert_nil SystemSetting.read("emergency_revocation")
    assert_equal 0, @platform.writes
    assert AuditEvent.exists?(access_grant: grant, event_type: "activation_cancelled", actor: admin)
  end

  test "Slack failure preserves the pending request and retries the escaped message" do
    slack = FakeSlack.new
    config = Struct.new(:base_url, :slack_webhook_url).new("https://apppass.example.test", "configured")
    notifier = AppPass::Notifier.new(config:, slack:)
    workflow = AppPass::Workflow.new(platform: @platform, notifier:)
    worker = AppPass::Worker.new(platform: @platform, notifier:)
    request = workflow.submit!(
      actor: @requester, app: @app, permissions: ["operate"], duration: 180,
      reason: "Investigate checkout errors with <!channel>."
    )
    notice = Notification.find_by!(access_request: request, audience: "approvers")

    worker.tick
    assert_equal "pending", request.reload.status
    assert_nil notice.reload.delivered_at
    assert_equal 1, notice.attempts
    assert_includes slack.deliveries.first, "&lt;!channel&gt;"
    assert_includes slack.deliveries.first, "<https://apppass.example.test/requests/#{request.id}|Review request>"

    travel_to(notice.next_attempt_at + 1.second) { worker.tick }
    assert notice.reload.delivered_at
    assert_equal 2, notice.attempts
    assert_equal slack.deliveries.first, slack.deliveries.last
  end

  test "protected app cannot receive a request" do
    @app.update!(protected: true)
    assert_raises(AppPass::PlatformError) { submit }
    assert_equal 0, AccessRequest.where(team_app: @app).count
    assert_equal 0, @platform.writes
  end

  private

  def create_user(email)
    user = User.create!(heroku_id: SecureRandom.uuid, email:, name: email, role: "member")
    @platform.members[user.heroku_id] = { heroku_id: user.heroku_id, email: user.email, name: user.name, role: user.role }
    user
  end

  def submit(permissions: ["operate"])
    @workflow.submit!(
      actor: @requester, app: @app, permissions:, duration: 180,
      reason: "Investigate the checkout failure."
    )
  end

  def approve(request, acknowledge_manage: false)
    @workflow.decide!(actor: @approver, request:, decision: "approve", acknowledge_manage:)
    AccessGrant.find_by!(access_request: request)
  end

  def submit_extension(grant)
    @workflow.extend!(
      actor: @requester, grant:, duration: 180,
      reason: "Continue investigating the checkout failure."
    )
  end
end
