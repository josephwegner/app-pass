require "minitest/autorun"
require_relative "../../app/services/app_pass/platform_error"
require_relative "../../app/services/app_pass/permission_snapshot"
require_relative "../../app/services/app_pass/heroku"
require_relative "../../app/services/app_pass/slack"

class PlatformTest < Minitest::Test
  TEAM = "dd970e67-4dec-49b5-a20d-6dfc17aad53d".freeze
  APP = "986120d5-d2a2-41b5-89a5-9613b3b11e84".freeze
  PROTECTED = "f00db229-3104-45ca-8666-70d2748a0fdf".freeze
  OUTSIDE = "6c779cb0-4d30-4fd6-b25a-2fe98a7c19e9".freeze
  USER = "f6614c30-b127-4469-b344-db1e9b1437dc".freeze
  EMAIL = "requester+access@example.test".freeze
  COLLABORATOR = "/teams/apps/#{APP}/collaborators".freeze
  PERSON = "#{COLLABORATOR}/requester%2Baccess%40example.test".freeze
  TEAM_PATH = "/apps/#{PROTECTED}".freeze
  MEMBERS = "/teams/#{TEAM}/members".freeze
  APPS = "/teams/#{TEAM}/apps".freeze

  Config = Struct.new(:team, :protected_app_id, :runtime_app_id, :team_auth_token, :slack_webhook_url, :demo?)
  Response = Struct.new(:code, :body, :each_header)

  def setup
    @requests = []
    @script = []
    @config = Config.new("joew-test", PROTECTED, PROTECTED, "opaque-token", nil, false)
    @api = AppPass::Heroku.new(config: @config, transport: method(:transport), sleeper: ->(_) {})
  end

  def teardown
    assert_empty @script, "expected calls remaining"
  end

  def test_lists_all_pages_using_next_range
    team_response
    respond("GET", APPS, [app_json], status: 206, headers: { "next-range" => "name checkout-api..; max=200" })
    respond("GET", APPS, [app_json(PROTECTED).merge(team: { name: "joew-test" })])

    results = @api.list_apps
    assert_equal [APP, PROTECTED], results.map { |app| app[:heroku_id] }
    assert_equal [TEAM, TEAM], results.map { |app| app[:team_id] }
    assert_equal "name checkout-api..; max=200", @requests.last["Range"]
  end

  def test_decodes_gzip_inventory_with_a_resource_range
    team_response
    respond("GET", APPS, Zlib.gzip(JSON.generate([app_json])), status: 206,
      headers: { "content-encoding" => "gzip", "content-range" => "name checkout-api..checkout-api; max=1", "next-range" => "name checkout-api.." })
    respond("GET", APPS, Zlib.gzip(JSON.generate([app_json(PROTECTED)])), headers: { "content-encoding" => "gzip" })

    assert_equal [APP, PROTECTED], @api.list_apps.map { |app| app[:heroku_id] }
    assert_equal "gzip, identity", @requests.last["Accept-Encoding"]
  end

  def test_redacts_corrupt_gzip_and_reads_compressed_not_found_markers
    respond("GET", TEAM_PATH, "bad gzip bytes", headers: { "content-encoding" => "gzip" })
    failure = assert_category(:invalid_response) { @api.team! }
    refute_includes failure.message, "bad gzip bytes"
    assert_nil failure.cause

    respond("GET", "/apps/#{APP}", Zlib.gzip(JSON.generate(id: "not_found")), status: 404, headers: { "content-encoding" => "gzip" })
    team_response
    respond("GET", APPS, [app_json(PROTECTED)])
    assert_nil @api.app(APP)
  end

  def test_derives_team_from_the_protected_app_and_rejects_a_wrong_team
    respond("GET", TEAM_PATH, app_json(PROTECTED).merge(team: { id: OUTSIDE, name: "wrong-team" }))
    assert_category(:unsafe_target) { @api.team! }

    respond("GET", TEAM_PATH, { id: "not_found" }, status: 404)
    assert_category(:unsafe_target) { @api.team! }

    @config.team = TEAM
    team_response
    assert_equal({ id: TEAM, name: "joew-test" }, @api.team!)
  end

  def test_uses_stable_account_id_for_membership_and_excludes_collaborators
    team_response
    respond("GET", MEMBERS, [member_json(user_id: OUTSIDE)], status: 206, headers: { "next-range" => "email old.." })
    respond("GET", MEMBERS, [member_json(role: "collaborator")])

    assert_nil @api.member(USER)
  end

  def test_reads_explicit_collaborator_and_conditionally_updates_permissions
    target_responses
    respond("GET", PERSON, collaborator_json, headers: { "etag" => '"permissions-a"' })
    team_response
    respond("GET", MEMBERS, [member_json])
    target_responses
    respond("PATCH", PERSON, {})

    current = @api.permissions(APP, USER, EMAIL)
    assert_equal %w[deploy view], current.permissions
    @api.write_permissions(APP, USER, EMAIL, %w[operate view deploy], current: current)

    write = @requests.last
    assert_equal '"permissions-a"', write["If-Match"]
    assert_equal({ "permissions" => %w[deploy operate view] }, JSON.parse(write.body))
  end

  def test_creates_a_collaborator_for_the_stable_user_with_baseline_view
    target_responses
    respond("GET", PERSON, { id: "not_found" }, status: 404)
    target_responses
    respond("GET", COLLABORATOR, [])
    team_response
    respond("GET", MEMBERS, [member_json])
    target_responses
    respond("POST", COLLABORATOR, {}, status: 201)

    current = @api.permissions(APP, USER, EMAIL)
    refute current.exists?
    assert_equal %w[view], current.permissions
    @api.write_permissions(APP, USER, EMAIL, %w[view operate], current: current)
    assert_equal({ "permissions" => %w[operate view], "user" => USER, "silent" => true }, JSON.parse(@requests.last.body))
  end

  def test_permission_reads_reject_a_nonmatching_account
    target_responses
    respond("GET", PERSON, collaborator_json.merge(user: { id: OUTSIDE, email: EMAIL }))

    assert_category :unsafe_target do
      @api.permissions(APP, USER, EMAIL)
    end
  end

  def test_finds_and_revokes_a_renamed_collaborator_by_heroku_user_id
    target_responses
    respond("GET", PERSON, { id: "not_found" }, status: 404)
    target_responses
    renamed = collaborator_json.merge(user: { id: USER, email: "new@example.test" })
    respond("GET", COLLABORATOR, [renamed])
    respond("GET", "#{COLLABORATOR}/new%40example.test", renamed, headers: { "etag" => '"permissions-b"' })
    target_responses
    respond("PATCH", "#{COLLABORATOR}/new%40example.test", {})

    current = @api.permissions(APP, USER, EMAIL)
    assert_equal "new@example.test", current.email
    assert_equal %w[deploy view], current.permissions
    @api.write_permissions(APP, USER, EMAIL, %w[view], current: current)
    assert_equal '"permissions-b"', @requests.last["If-Match"]
  end

  def test_rejects_control_plane_and_runtime_identity_mismatch_without_writes
    assert_category :unsafe_target do
      @api.permissions(PROTECTED, USER, EMAIL)
    end

    @config.runtime_app_id = OUTSIDE
    assert_category :unsafe_target do
      @api.write_permissions(APP, USER, EMAIL, %w[view], current: snapshot)
    end
    @config.runtime_app_id = nil
    assert_category :unsafe_target do
      @api.write_permissions(APP, USER, EMAIL, %w[view], current: snapshot)
    end
    assert_empty @requests
  end

  def test_revalidates_the_target_team_before_a_removal_and_never_writes_transferred_app
    team_response
    respond("GET", "/apps/#{APP}", app_json(APP, team_id: OUTSIDE))

    assert_category :unsafe_target do
      @api.write_permissions(APP, USER, EMAIL, %w[view], current: snapshot)
    end
    assert @requests.all? { |request| request.method == "GET" }
  end

  def test_distinguishes_api_not_found_from_forbidden_and_conflicting_inventory
    respond("GET", "/apps/#{APP}", { id: "forbidden" }, status: 403)
    assert_category :unauthorized do
      @api.app(APP)
    end

    respond("GET", "/apps/#{APP}", { id: "not_found" }, status: 404)
    team_response
    respond("GET", APPS, [app_json])
    assert_category :unavailable do
      @api.app(APP)
    end

    respond("GET", "/apps/#{APP}", { id: "not_found" }, status: 404)
    team_response
    respond("GET", APPS, [app_json(PROTECTED)])
    assert_nil @api.app(APP)
  end

  def test_a_rate_limit_exposes_safe_retry_delay
    respond("GET", TEAM_PATH, { id: "rate_limit", message: "raw provider body" }, status: 429, headers: { "retry-after" => "42" })

    error = assert_category(:rate_limited) { @api.team! }
    assert_equal 42, error.retry_after
    refute_includes error.message, "raw provider body"
  end

  def test_retries_safe_reads_and_never_replays_a_write
    respond("GET", TEAM_PATH, { id: "server_error" }, status: 500)
    team_response
    assert_equal TEAM, @api.team![:id]

    target_responses
    respond("PATCH", PERSON, { message: "private details" }, status: 503)
    error = assert_category :unavailable do
      @api.write_permissions(APP, USER, EMAIL, %w[view], current: snapshot)
    end
    assert error.mutation_possible?
    assert_equal 1, @requests.count { |request| request.method == "PATCH" }
  end

  def test_distinguishes_definite_write_refusals_from_ambiguity
    target_responses
    respond("PATCH", PERSON, { id: "precondition_failed" }, status: 412)
    error = assert_category(:conflict) { @api.write_permissions(APP, USER, EMAIL, %w[view], current: snapshot) }
    refute error.mutation_possible?

    respond("GET", TEAM_PATH, {}, status: 503)
    respond("GET", TEAM_PATH, {}, status: 503)
    error = assert_category(:unavailable) { @api.write_permissions(APP, USER, EMAIL, %w[view], current: snapshot) }
    refute error.mutation_possible?
  end

  def test_slack_refuses_redirects_and_redacts_provider_body
    @config.slack_webhook_url = "https://hooks.slack.com/services/T01/B01/private"
    slack = AppPass::Slack.new(config: @config, transport: method(:transport))
    respond("POST", "/services/T01/B01/private", "private", status: 302, headers: { "location" => "https://out.example.test" })

    assert slack.configured?
    error = assert_raises(AppPass::Slack::Error) { slack.deliver("A lease is ready to review.") }
    refute_includes error.message, "private"
    assert_equal false, JSON.parse(@requests.last.body)["unfurl_links"]

    @config.slack_webhook_url = "https://hooks.slack.com.out.example.test/services/T01/B01/private"
    refute slack.configured?
  end

  private

  def team_response
    respond("GET", TEAM_PATH, app_json(PROTECTED))
  end

  def target_responses
    team_response
    respond("GET", "/apps/#{APP}", app_json)
  end

  def app_json(app_id = APP, team_id: TEAM)
    { id: app_id, name: "checkout-api", team: { id: team_id, name: "joew-test" }, region: { name: "us" }, space: nil }
  end

  def member_json(user_id: USER, role: "member")
    { id: "a43812aa-2c8b-448c-b7cc-03e7621e8f96", role: role, user: { id: user_id, email: EMAIL, name: "Example Member" } }
  end

  def collaborator_json
    { app: { id: APP }, user: { id: USER, email: EMAIL }, permissions: [{ name: "view" }, { name: "deploy" }] }
  end

  def snapshot
    AppPass::PermissionSnapshot.new(permissions: %w[view deploy], exists: true, etag: '"opaque"', app_id: APP, user_id: USER, email: EMAIL)
  end

  def respond(method, path, data, status: 200, headers: {})
    body = data.is_a?(String) ? data : JSON.generate(data)
    @script << [method, path, Response.new(status.to_s, body, headers)]
  end

  def transport(uri, request)
    @requests << request
    expected_method, expected_path, response = @script.shift
    assert_equal [expected_method, expected_path], [request.method, uri.path]
    assert_equal "Bearer opaque-token", request["Authorization"] if uri.host == "api.heroku.com"
    response
  end

  def assert_category(category, &block)
    error = assert_raises(AppPass::PlatformError, &block)
    assert_equal category, error.category
    error
  end
end
