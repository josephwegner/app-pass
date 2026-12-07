require "json"
require "net/http"
require "uri"

module AppPass
  class Slack
    class Error < StandardError; end

    HOSTS = %w[hooks.slack.com hooks.slack-gov.com].freeze
    WEBHOOK_PATH = %r{\A/services/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+\z}

    def initialize(config: AppPass.config, transport: nil)
      @config = config
      @transport = transport || method(:send_request)
    end

    def configured?
      !destination.nil?
    end

    def deliver(text)
      return true if @config.demo?

      uri = destination
      raise Error, "A valid Slack incoming webhook is required." unless uri

      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/json"
      request.body = JSON.generate(text: text, unfurl_links: false, unfurl_media: false)
      response = @transport.call(uri, request)
      raise Error, "Slack rejected the notification." unless response.code.to_i == 200 && response.body.to_s.strip == "ok"

      true
    rescue Timeout::Error, SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse
      raise Error, "Slack notification delivery failed.", cause: nil
    end

    private

    def destination
      uri = URI.parse(@config.slack_webhook_url.to_s)
      if uri.is_a?(URI::HTTPS) && HOSTS.include?(uri.host) && uri.port == 443 &&
          uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil? && WEBHOOK_PATH.match?(uri.path)
        uri
      end
    rescue URI::InvalidURIError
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
  end
end
