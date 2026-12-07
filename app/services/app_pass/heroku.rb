require "json"
require "net/http"
require "uri"
require "zlib"

module AppPass
  class Heroku
    API = "https://api.heroku.com".freeze
    ACCEPT = "application/vnd.heroku+json; version=3".freeze
    UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i
    PERMISSION_NAME = /\A[a-z][a-z0-9_-]*\z/
    TEAM_ROLES = %w[admin member owner viewer].freeze
    REQUESTS = { get: Net::HTTP::Get, patch: Net::HTTP::Patch, post: Net::HTTP::Post }.freeze

    def initialize(config: AppPass.config, transport: nil, sleeper: Kernel.method(:sleep))
      @config = config
      @transport = transport || method(:send_request)
      @sleeper = sleeper
    end

    def team!
      selector = @config.team
      protected_id = identifier(@config.protected_app_id, category: :unsafe_target)
      team = app_record(protected_id)["team"]
      raise PlatformError.new(:unsafe_target) unless team.is_a?(Hash)

      result = { id: identifier(team["id"]), name: string(team["name"]) }
      unless selector.is_a?(String) && result.values.any? { |value| value.casecmp?(selector) }
        raise PlatformError.new(:unsafe_target)
      end

      result
    rescue PlatformError => error
      raise unless error.category == :not_found

      raise PlatformError.new(:unsafe_target), cause: nil
    end

    def list_apps
      team = team!
      collection("/teams/#{team.fetch(:id)}/apps").map do |data|
        entry = normalize_app(data)
        # The team inventory may include only team.name. The URL establishes scope for inventory.
        owner = object(object(data)["team"])
        valid_owner = entry[:team_id] ? entry[:team_id] == team[:id] : owner["name"] == team[:name]
        raise PlatformError.new(:invalid_response) unless valid_owner

        entry.merge(team_id: team[:id])
      end
    end

    def member(heroku_user_id)
      user_id = identifier(heroku_user_id, category: :unsafe_target)
      team_id = team!.fetch(:id)
      matches_user = ->(row) { identifier(object(row["user"])["id"]) == user_id }
      entry = collection("/teams/#{team_id}/members", stop_when: matches_user).find(&matches_user)
      return unless entry && TEAM_ROLES.include?(entry["role"])

      user = object(entry["user"])
      { heroku_id: user_id, email: string(user["email"]), name: optional_string(user["name"]), role: entry["role"] }
    end

    def app(heroku_app_id)
      app_id = identifier(heroku_app_id, category: :unsafe_target)
      normalize_app(app_record(app_id))
    rescue PlatformError => error
      raise unless error.category == :not_found

      # Require healthy team authorization and consistent inventory before classifying a UUID 404.
      raise PlatformError.new(:unavailable) if list_apps.any? { |entry| entry[:heroku_id] == app_id }

      nil
    end

    def permissions(heroku_app_id, heroku_user_id, email)
      app_id = identifier(heroku_app_id, category: :unsafe_target)
      user_id = identifier(heroku_user_id, category: :unsafe_target)
      validate_target(app_id)
      collaborator_permissions(app_id, user_id, email)
    end

    def write_permissions(heroku_app_id, heroku_user_id, _email, permissions, current:)
      attempted = false
      app_id = identifier(heroku_app_id, category: :unsafe_target)
      user_id = identifier(heroku_user_id, category: :unsafe_target)
      unless current.is_a?(PermissionSnapshot) && [app_id, user_id] == [current.app_id, current.user_id]
        raise PlatformError.new(:unsafe_target)
      end

      desired = permission_names(permissions)
      if (desired - current.permissions).any?
        active_member = member(user_id)
        raise PlatformError.new(:unsafe_target) unless active_member && active_member[:email].casecmp?(current.email)
      elsif !current.exists?
        return
      end

      validate_target(app_id, mutation: true)
      path = "/teams/apps/#{app_id}/collaborators"
      if current.exists?
        raise PlatformError.new(:invalid_response) if current.etag.to_s.empty?

        collaborator_path = "#{path}/#{segment(current.email)}"
        attempted = true
        request(:patch, collaborator_path, headers: { "If-Match" => current.etag }, body: { permissions: desired })
      else
        # A stable account ID makes creation independent of email changes and case.
        attempted = true
        request(:post, path, body: { user: user_id, permissions: desired, silent: true })
      end
      nil
    rescue PlatformError => error
      raise if attempted || !error.mutation_possible?

      raise PlatformError.new(error.category, retry_after: error.retry_after, mutation_possible: false), cause: nil
    end

    private

    def app_record(app_id)
      data, = request(:get, "/apps/#{app_id}")
      record = object(data)
      raise PlatformError.new(:invalid_response) unless identifier(record["id"]) == app_id

      record
    end

    def validate_target(app_id, mutation: false)
      configured_id = @config.protected_app_id.to_s.downcase
      runtime_id = @config.runtime_app_id.to_s.downcase
      if mutation && (!UUID.match?(configured_id) || runtime_id != configured_id)
        raise PlatformError.new(:unsafe_target)
      end
      if [configured_id, runtime_id].include?(app_id)
        raise PlatformError.new(:unsafe_target)
      end

      team_id = team!.fetch(:id)
      target = app(app_id)
      raise PlatformError.new(:app_deleted) unless target
      raise PlatformError.new(:unsafe_target) unless target[:team_id] == team_id
    end

    def collaborator_permissions(app_id, user_id, email)
      read_collaborator(app_id, user_id, email)
    rescue PlatformError => error
      raise unless error.category == :not_found

      # Our last-known email may be stale. Establish absence by the immutable account ID.
      validate_target(app_id)
      matches_user = ->(entry) { identifier(object(entry["user"])["id"]) == user_id }
      collaborator = collection("/teams/apps/#{app_id}/collaborators", stop_when: matches_user).find(&matches_user)
      if collaborator
        actual_email = string(collaborator.fetch("user")["email"])
        return read_collaborator(app_id, user_id, actual_email)
      end

      PermissionSnapshot.new(permissions: ["view"], exists: false, app_id: app_id, user_id: user_id, email: email)
    end

    def read_collaborator(app_id, user_id, email)
      data, headers = request(:get, "/teams/apps/#{app_id}/collaborators/#{segment(email)}")
      collaborator = object(data)
      collaborator_app = identifier(object(collaborator["app"])["id"])
      user = object(collaborator["user"])
      collaborator_user = identifier(user["id"])
      unless collaborator_app == app_id && collaborator_user == user_id
        raise PlatformError.new(:unsafe_target)
      end

      values = array(collaborator["permissions"]).map { |entry| object(entry)["name"] }
      PermissionSnapshot.new(permissions: permission_names(values), exists: true, etag: headers["etag"],
        app_id: app_id, user_id: user_id, email: string(user["email"]))
    end

    def collection(path, stop_when: nil)
      rows = []
      seen_ranges = {}
      headers = {}
      loop do
        data, response_headers, status = request(:get, path, headers: headers)
        page = array(data).map { |entry| object(entry) }
        if stop_when && (match = page.find(&stop_when))
          return [match]
        end

        rows.concat(page)
        return rows unless status == 206

        next_range = string(response_headers["next-range"])
        raise PlatformError.new(:invalid_response) if seen_ranges[next_range] || next_range.match?(/[\r\n]/)

        seen_ranges[next_range] = true
        headers = { "Range" => next_range }
      end
    end

    def normalize_app(data)
      app = object(data)
      {
        heroku_id: identifier(app["id"]), name: string(app["name"]),
        team_id: optional_identifier(optional_object(app["team"])["id"]),
        region: optional_string(optional_object(app["region"])["name"]),
        space: optional_string(optional_object(app["space"])["name"])
      }
    end

    def request(method, path, headers: {}, body: nil, retry_read: true)
      token = @config.team_auth_token.to_s
      raise PlatformError.new(:unauthorized) if token.empty? || token.match?(/[\r\n]/)

      uri = URI.parse(API + path)
      req = REQUESTS.fetch(method).new(uri)
      req["Accept"] = ACCEPT
      req["Accept-Encoding"] = "gzip, identity"
      req["Authorization"] = "Bearer #{token}"
      headers.each { |name, value| req[name] = value }
      if body
        req["Content-Type"] = "application/json"
        req.body = JSON.generate(body)
      end

      response = @transport.call(uri, req)
      status = response.code.to_i
      response_headers = response.each_header.to_h
      unless (200..299).cover?(status)
        error_body = response_body(response, response_headers) if status == 404
        raise response_error(status, error_body, response_headers)
      end

      data = JSON.parse(response_body(response, response_headers)) if method == :get
      [data, response_headers, status]
    rescue JSON::ParserError, ArgumentError, Zlib::Error
      raise PlatformError.new(:invalid_response), cause: nil
    rescue Timeout::Error, SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, PlatformError => error
      failure = error.is_a?(PlatformError) ? error : PlatformError.new(:unavailable)
      if retry_read && method == :get && failure.category == :unavailable
        @sleeper.call(0.1)
        return request(method, path, headers: headers, body: body, retry_read: false)
      end
      raise failure, cause: nil
    end

    def response_body(response, headers)
      body = response.body.to_s
      case headers["content-encoding"]&.downcase
      when "gzip", "x-gzip"
        # Heroku uses Content-Range for collection pagination. Net::HTTP skips
        # decompression on responses with that header, even though they contain a whole gzip stream.
        Zlib.gunzip(body)
      when nil, "identity"
        body
      else
        raise PlatformError.new(:invalid_response)
      end
    end

    def response_error(status, body, headers)
      category = case status
      when 401, 403 then :unauthorized
      when 404 then parse_error_id(body) == "not_found" ? :not_found : :invalid_response
      when 409, 412 then :conflict
      when 429 then :rate_limited
      when 500..599 then :unavailable
      else :invalid_response
      end
      retry_after = headers["retry-after"]
      seconds = retry_after.to_i if retry_after&.match?(/\A\d+\z/)
      PlatformError.new(category, retry_after: seconds)
    end

    def parse_error_id(body)
      data = JSON.parse(body.to_s)
      data["id"] if data.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def send_request(uri, request)
      http = Net::HTTP.new(uri.host, uri.port, nil)
      http.use_ssl = true
      http.open_timeout = 2
      http.read_timeout = 3
      http.write_timeout = 2
      http.max_retries = 0
      http.start { |connection| connection.request(request) }
    end

    def segment(value)
      unless value.is_a?(String) && !value.empty? && !value.match?(/[\x00-\x20\x7f]/) && !%w[. ..].include?(value)
        raise PlatformError.new(:unsafe_target)
      end

      URI.encode_www_form_component(value).gsub("+", "%20")
    end

    def identifier(value, category: :invalid_response)
      raise PlatformError.new(category) unless value.is_a?(String) && UUID.match?(value)

      value.downcase
    end

    def optional_identifier(value)
      identifier(value) unless value.nil?
    end

    def optional_object(value)
      value.nil? ? {} : object(value)
    end

    def optional_string(value)
      string(value) unless value.nil?
    end

    def object(value)
      raise PlatformError.new(:invalid_response) unless value.is_a?(Hash)

      value
    end

    def string(value)
      raise PlatformError.new(:invalid_response) unless value.is_a?(String) && !value.empty?

      value
    end

    def array(value)
      raise PlatformError.new(:invalid_response) unless value.is_a?(Array)

      value
    end

    def permission_names(value)
      names = array(value)
      unless names.all? { |name| name.is_a?(String) && PERMISSION_NAME.match?(name) }
        raise PlatformError.new(:invalid_response)
      end

      names.uniq.sort
    end
  end
end
