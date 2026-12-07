class AppPassController < ApplicationController
  READ_MEMBERSHIP_TTL = 45.seconds
  OUTAGE_MEMBERSHIP_TTL = 10.minutes
  PRIVILEGED_READS = %w[approvals audit settings].freeze

  before_action :prevent_cache
  before_action :require_member!, except: %i[login demo_login logout]
  before_action :require_approver!, only: %i[approvals audit decide_request]
  before_action :require_admin!, only: %i[settings set_requests_enabled revoke_all retry_grant]
  helper_method :current_user
  rescue_from ActiveRecord::RecordNotFound, with: :render_not_found
  rescue_from AppPass::PlatformError, with: :platform_unavailable
  rescue_from AppPass::Workflow::Error, with: :workflow_error

  def login
    @bouncer_csrf = Rack::Protection::AuthenticityToken.token(request.env.fetch("rack.session")) unless AppPass.config.demo?
  end

  def demo_login
    return head :not_found unless AppPass.config.demo?

    member = AppPass::DemoPlatform::MEMBERS[params[:role].to_s]
    return head :bad_request unless member

    reset_session
    session[:demo_user_id] = member.fetch(:heroku_id)
    redirect_to apps_path, status: :see_other
  end

  def logout
    reset_session
    redirect_to login_path, status: :see_other
  end

  def apps
    refresh_inventory
    @requests_enabled = SystemSetting.read("requests_enabled", AppPass.config.requests_enabled?)
    @platform_health = SystemSetting.read("platform_health", {})
    @inventory_degraded ||= !%w[available].include?(@platform_health["status"])
    @app_states = current_user.access_requests.pending.where(kind: "access").index_by(&:team_app_id)
    @app_states.merge!(current_user.access_grants.open.includes(:access_request).index_by(&:team_app_id))
    relation = TeamApp.available
    relation = name_search(relation, :name, params[:q])
    @apps = relation.order(name: params[:sort] == "desc" ? :desc : :asc).to_a
    @apps.select! { |app| app_state_matches?(app) }
  end

  def refresh_apps
    refresh_inventory(force: true)
    redirect_to apps_path, status: :see_other,
      notice: @inventory_degraded ? "Heroku is unavailable. Showing the last synced apps." : "App directory refreshed."
  end

  def new_request
    @app = TeamApp.available.find(params[:app_id])
    return render_not_found if @app.protected?

    @current_permissions = if %w[admin owner].include?(current_user.role)
      ["view", *AppPass::PERMISSIONS]
    else
      platform.permissions(@app.heroku_id, current_user.heroku_id, current_user.email).permissions
    end
    @grant = current_user.access_grants.open.find_by(team_app: @app)
    @request = current_user.access_requests.pending.find_by(team_app: @app, kind: "access")
    @requests_enabled = SystemSetting.read("requests_enabled", AppPass.config.requests_enabled?)
  end

  def create_request
    item = workflow.submit!(actor: current_user, app: TeamApp.find(params[:app_id]),
      permissions: params.permit(permissions: [])[:permissions] || [],
      duration: params[:duration], reason: params[:reason], reference: params[:reference])
    redirect_to request_path(item), status: :see_other, notice: "Request submitted."
  end

  def my_access
    @pending_requests = current_user.access_requests.pending.includes(:team_app).order(created_at: :desc)
    @active_grants = current_user.access_grants.open.includes(:team_app, access_request: :approver).order(created_at: :desc)
    @recent_requests = current_user.access_requests.where.not(status: "pending").includes(:team_app, :access_grant)
      .order(created_at: :desc).limit(30)
    @notifications = Notification.where(recipient: current_user).order(created_at: :desc).limit(10)
  end

  def request_detail
    @request = visible_request
    @app = @request.team_app
    @grant = @request.access_grant || @request.parent_grant
    related = AuditEvent.where(access_request: @request)
    related = related.or(AuditEvent.where(access_grant: @grant)) if @grant
    @audit_events = related.includes(:actor, :team_app, :access_grant, access_request: %i[requester approver])
      .order(:created_at, :id)
    return unless current_user.approver? && @request.pending?

    @recent_requests = @request.requester.access_requests.where.not(id: @request.id).includes(:team_app)
      .order(created_at: :desc).limit(8)
    @active_grants = @request.requester.access_grants.open.includes(:team_app, :access_request).order(created_at: :desc)
    begin
      member = platform.member(@request.requester.heroku_id)
      @current_permissions = if member && %w[admin owner].include?(member.fetch(:role))
        ["view", *AppPass::PERMISSIONS]
      elsif member
        platform.permissions(@app.heroku_id, @request.requester.heroku_id, member.fetch(:email)).permissions
      end
    rescue AppPass::PlatformError
      @current_permissions = nil
    end
  end

  def decide_request
    item = visible_request
    workflow.decide!(actor: current_user, request: item, decision: params[:decision], duration: params[:duration],
      reason: params[:reason], acknowledge_manage: params[:acknowledge_manage] == "1")
    redirect_to request_path(item), status: :see_other, notice: "Decision recorded."
  end

  def cancel_request
    item = visible_request
    workflow.cancel!(actor: current_user, request: item)
    redirect_to request_path(item), status: :see_other, notice: "Request cancelled."
  end

  def extend_grant
    item = workflow.extend!(actor: current_user, grant: visible_grant, duration: params[:duration],
      reason: params[:reason], reference: params[:reference])
    redirect_to request_path(item), status: :see_other, notice: "Extension requested."
  end

  def revoke_grant
    grant = visible_grant
    workflow.revoke!(actor: current_user, grant:, reason: params[:reason])
    redirect_to request_path(grant.access_request), status: :see_other, notice: "Revocation queued."
  end

  def retry_grant
    grant = visible_grant
    workflow.retry!(actor: current_user, grant:)
    redirect_to request_path(grant.access_request), status: :see_other, notice: "Revocation retry queued."
  end

  def approvals
    @pending_requests = AccessRequest.pending.includes(:requester, :team_app).order(:created_at)
    @active_grants = AccessGrant.open.includes(:team_app, :user, :access_request).order(created_at: :desc)
    @recent_requests = AccessRequest.where.not(status: "pending").where.not(id: AccessGrant.open.select(:access_request_id)).includes(:requester, :team_app, :access_grant)
      .order(updated_at: :desc).limit(30)
  end

  def audit
    base = AuditEvent.left_joins(:team_app, access_request: %i[requester approver])
      .includes(:actor, :team_app, :access_grant, access_request: %i[requester approver])
    [:user, :app, :approver, :reference].each do |filter|
      column = { user: "users.email", app: "team_apps.name", approver: "approvers_access_requests.email",
        reference: "access_requests.reference" }.fetch(filter)
      base = name_search(base, column, params[filter])
    end
    base = name_search(base, "audit_events.event_type", params[:q])
    base = base.where(access_requests: { status: params[:status] }) if params[:status].present?
    if AppPass::PERMISSIONS.include?(params[:permission])
      base = base.where("? = ANY(access_requests.requested_permissions)", params[:permission])
    end
    from = parse_date(params[:from])
    to = parse_date(params[:to])
    base = base.where("audit_events.created_at >= ?", from.beginning_of_day) if from
    base = base.where("audit_events.created_at < ?", to.tomorrow.beginning_of_day) if to
    @audit_events = base.order(created_at: :desc, id: :desc).limit(250)
  end

  def settings
    @requests_enabled = SystemSetting.read("requests_enabled", AppPass.config.requests_enabled?)
    @worker_heartbeat = SystemSetting.read("worker_heartbeat")
    @last_platform_success = SystemSetting.read("last_platform_success")
    @platform_health = SystemSetting.read("platform_health", { "status" => "unknown" })
    @slack_health = SystemSetting.read("slack_health", { "status" => AppPass.slack.configured? ? "waiting" : "unconfigured" })
    @protected_apps = TeamApp.where(protected: true)
  end

  def set_requests_enabled
    return head :bad_request unless %w[0 1].include?(params[:enabled])

    workflow.set_requests_enabled!(actor: current_user, enabled: params[:enabled] == "1")
    redirect_to settings_path, status: :see_other, notice: "Request settings updated."
  end

  def revoke_all
    workflow.revoke_all!(actor: current_user, confirmation: params[:confirmation])
    redirect_to approvals_path, status: :see_other, notice: "Emergency revocation queued."
  end

  private

  def prevent_cache
    response.headers["Cache-Control"] = "no-store"
  end

  def current_user = @current_user

  def platform = @platform ||= AppPass.platform

  def workflow = @workflow ||= AppPass::Workflow.new(platform:)

  def require_member!
    identity = authenticated_identity
    return redirect_to login_path unless identity

    id = identity.fetch(:heroku_id)
    email = identity[:email]
    known = User.find_by(heroku_id: id)
    if cached_membership_eligible? && known&.last_authenticated_at && session[:verified_user_id] == id &&
        known.last_team_verified_at && email&.casecmp?(known.email) && known.last_team_verified_at > READ_MEMBERSHIP_TTL.ago
      @current_user = known
      return
    end

    member = platform.member(id)
    unless member && email&.casecmp?(member.fetch(:email))
      known&.update!(last_team_verified_at: nil)
      return render :forbidden, status: :forbidden
    end

    @current_user = User.record_membership!(member.merge(name: identity[:name].presence || member[:name]),
      authenticated: session[:verified_user_id] != id)
    session[:verified_user_id] = id
  rescue AppPass::PlatformError => error
    AppPass::Inventory.record_failure(error)
    if cached_membership_eligible? && session[:verified_user_id] == id && email&.casecmp?(known&.email.to_s) &&
        known&.last_team_verified_at && known.last_team_verified_at > OUTAGE_MEMBERSHIP_TTL.ago &&
        %i[unauthorized unavailable rate_limited].include?(error.category)
      @current_user = known
      return
    end
    if error.category == :unauthorized
      @unavailable_message = "Heroku refused the team membership check. AppPass access is paused until a supported authorization is configured."
    end
    render :unavailable, status: :service_unavailable
  end

  def cached_membership_eligible?
    request.get? && !PRIVILEGED_READS.include?(action_name) && action_name != "request_detail"
  end

  def authenticated_identity
    if AppPass.config.demo?
      return AppPass::DemoPlatform::MEMBERS.values.find { |member| member.fetch(:heroku_id) == session[:demo_user_id] }
    end

    bouncer_user = request.env["bouncer.user"]
    return unless bouncer_user.is_a?(Hash) && bouncer_user["id"].present?

    { heroku_id: bouncer_user["id"], email: request.env["bouncer.email"], name: bouncer_user["name"] }
  end

  def require_approver!
    render :forbidden, status: :forbidden unless current_user.approver?
  end

  def require_admin!
    render :forbidden, status: :forbidden unless current_user.admin?
  end

  def visible_request
    scope = current_user.approver? ? AccessRequest.all : current_user.access_requests
    scope.find(params[:id])
  end

  def visible_grant
    scope = current_user.approver? ? AccessGrant.all : current_user.access_grants
    scope.find(params[:id])
  end

  def refresh_inventory(force: false)
    AppPass::Inventory.new(platform:).refresh!(force:)
  rescue AppPass::PlatformError
    @inventory_degraded = true
  end

  def app_state_matches?(app)
    state = @app_states[app.id]
    case params[:state]
    when "pending" then state.is_a?(AccessRequest)
    when "active" then state.is_a?(AccessGrant)
    when "none" then state.nil?
    else true
    end
  end

  def name_search(relation, column, value)
    query = value.to_s.strip.first(100)
    return relation if query.blank?

    relation.where("#{column} ILIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(query)}%")
  end

  def parse_date(raw)
    Date.iso8601(raw.to_s) if raw.present?
  rescue Date::Error
    nil
  end

  def render_not_found
    render plain: "Not found", status: :not_found
  end

  def platform_unavailable(error)
    return render_not_found if %i[app_deleted unsafe_target].include?(error.category)

    AppPass::Inventory.record_failure(error) if %i[unauthorized unavailable rate_limited].include?(error.category)
    render :unavailable, status: :service_unavailable
  end

  def workflow_error(error)
    flash[:alert] = error.message
    destination = case action_name
    when "create_request" then new_app_request_path(params[:app_id])
    when "decide_request", "cancel_request" then request_path(params[:id])
    when "set_requests_enabled", "revoke_all" then settings_path
    else my_access_path
    end
    redirect_to destination, status: :see_other
  end
end
