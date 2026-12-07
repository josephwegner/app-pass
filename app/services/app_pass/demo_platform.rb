module AppPass
  class DemoPlatform
    TEAM_ID = "f2180086-8ffa-489d-a6c2-24cbfe295177".freeze
    PROTECTED_APP_ID = "d809ee06-57f2-4184-9e28-a1ed22825abd".freeze
    REQUESTER_ID = "1643bb2c-687f-4db7-81ec-e23e8954bc8f".freeze
    APPROVER_ID = "45864615-6b8a-4e6b-a6ee-60d2bba446e6".freeze
    TEST_APP_ID = "89957673-db0f-4542-a34c-a99e42fe2c15".freeze
    MEMBERS = {
      "requester" => { heroku_id: REQUESTER_ID, email: "requester@example.test", name: "Maya Chen", role: "member" }.freeze,
      "approver" => { heroku_id: APPROVER_ID, email: "approver@example.test", name: "Avery Patel", role: "member" }.freeze
    }.freeze
    APPS = [
      { heroku_id: PROTECTED_APP_ID, name: "apppass-control-plane", region: "us", space: nil }.freeze,
      { heroku_id: TEST_APP_ID, name: "jit-demo-production", region: "us", space: nil }.freeze,
      { heroku_id: "bb8ef327-2817-470f-8a5f-4b4f71cf880a", name: "checkout-api", region: "us", space: "production" }.freeze,
      { heroku_id: "7ed96afb-e386-4aaf-97e9-de12c104cfb5", name: "billing-worker", region: "eu", space: "production" }.freeze,
      { heroku_id: "ba46ba1a-f134-452f-a6d3-5ade9e9f123a", name: "customer-portal", region: "eu", space: nil }.freeze,
      { heroku_id: "5c46fbeb-b8f1-476f-8e4b-2a9d154eb44c", name: "platform-api-staging", region: "us", space: nil }.freeze,
      { heroku_id: "61146372-9cb9-46c4-ae91-38e95985850e", name: "events-ingest", region: "us", space: nil }.freeze
    ].freeze

    def initialize(config: AppPass.config)
      raise ArgumentError, "Enable local demo mode to use the demo platform." unless config.demo?

      @config = config
    end

    def team!
      { id: TEAM_ID, name: @config.team }
    end

    def list_apps
      APPS.map do |app|
        app.merge(heroku_id: app[:heroku_id] == PROTECTED_APP_ID ? @config.protected_app_id : app[:heroku_id], team_id: TEAM_ID)
      end
    end

    def app(heroku_app_id)
      list_apps.find { |entry| entry[:heroku_id] == heroku_app_id }
    end

    def member(heroku_user_id)
      MEMBERS.values.find { |entry| entry[:heroku_id] == heroku_user_id }&.dup
    end

    def permissions(heroku_app_id, heroku_user_id, email)
      validate_target(heroku_app_id, heroku_user_id, email)
      current = DemoCollaborator.find_by(heroku_app_id: heroku_app_id, heroku_user_id: heroku_user_id)
      PermissionSnapshot.new(permissions: current ? current.permissions : ["view"], exists: !current.nil?,
        app_id: heroku_app_id, user_id: heroku_user_id, email: email)
    end

    def write_permissions(heroku_app_id, heroku_user_id, email, permissions, current:)
      validate_target(heroku_app_id, heroku_user_id, email)
      unless current.is_a?(PermissionSnapshot) && [heroku_app_id, heroku_user_id, email] == [current.app_id, current.user_id, current.email]
        raise PlatformError.new(:unsafe_target)
      end

      DemoCollaborator.upsert({ heroku_app_id: heroku_app_id, heroku_user_id: heroku_user_id, permissions: permissions.uniq.sort },
        unique_by: %i[heroku_app_id heroku_user_id])
      nil
    end

    private

    def validate_target(app_id, user_id, email)
      raise PlatformError.new(:app_deleted) unless app(app_id)
      if [@config.protected_app_id, @config.runtime_app_id].include?(app_id) || member(user_id)&.fetch(:email) != email
        raise PlatformError.new(:unsafe_target)
      end
    end
  end
end
