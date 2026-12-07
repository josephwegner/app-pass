module AppPass
  class PermissionSnapshot
    attr_reader :permissions, :etag, :app_id, :user_id, :email

    def initialize(permissions:, exists:, app_id:, user_id:, email:, etag: nil)
      @permissions = permissions.map { |permission| permission.dup.freeze }.uniq.sort.freeze
      @exists = exists
      @app_id = app_id.dup.freeze
      @user_id = user_id.dup.freeze
      @email = email.dup.freeze
      @etag = etag&.dup&.freeze
      freeze
    end

    def exists?
      @exists
    end
  end
end
