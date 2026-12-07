module AppPass
  class Inventory
    CACHE_TIME = 5.minutes

    def initialize(platform: AppPass.platform)
      @platform = platform
    end

    def refresh!(force: false)
      return if !force && fresh?

      team = @platform.team!
      apps = @platform.list_apps
      configured = apps.find { |app| app.fetch(:heroku_id).casecmp?(AppPass.config.protected_app_id) }
      if configured.nil? || (AppPass.config.runtime_app_id && !AppPass.config.runtime_app_id.casecmp?(configured.fetch(:heroku_id)))
        raise PlatformError.new(:unsafe_target)
      end

      TeamApp.transaction do
        # Serialize snapshot writes across web processes and keep a failed refresh from hiding existing apps.
        TeamApp.connection.execute("SELECT pg_advisory_xact_lock(6350004882363700739)")
        next if !force && fresh?

        TeamApp.where.not(heroku_id: apps.map { |item| item.fetch(:heroku_id) }).update_all(available: false)
        TeamApp.upsert_all(apps.map { |app| row(app) }, unique_by: :heroku_id)
        SystemSetting.write!("inventory_refreshed_at", Time.current.iso8601)
        SystemSetting.write!("last_platform_success", Time.current.iso8601)
        SystemSetting.write!("platform_health", { "status" => "available", "at" => Time.current.iso8601, "team_id" => team.fetch(:id) })
      end
    rescue PlatformError => error
      self.class.record_failure(error)
      raise
    end

    def self.record_failure(error)
      SystemSetting.write!("platform_health", { "status" => error.category.to_s, "at" => Time.current.iso8601 })
    end

    private

    def fresh?
      stamp = SystemSetting.read("inventory_refreshed_at")
      stamp && Time.iso8601(stamp) > CACHE_TIME.ago
    end

    def row(app)
      app.slice(:heroku_id, :name, :region, :space).merge(
        available: true, protected: AppPass.config.protected?(app.fetch(:heroku_id)), last_synced_at: Time.current
      )
    end
  end
end
