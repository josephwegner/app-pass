module AppPass
  class Favicon
    def initialize(app)
      @app = app
    end

    def call(env)
      unless env["PATH_INFO"] == "/favicon.ico" && %w[GET HEAD].include?(env["REQUEST_METHOD"])
        return @app.call(env)
      end

      destination = env["HTTP_SEC_FETCH_DEST"].to_s
      navigation = destination == "document" || (destination.empty? && env["HTTP_ACCEPT"].to_s.include?("text/html"))

      # An older Bouncer session may still send a signed-in tab to the favicon.
      [302, {
        "location" => navigation ? "/" : "/app-pass/favicon.svg",
        "cache-control" => "no-store",
        "vary" => "Accept, Sec-Fetch-Dest"
      }, []]
    end
  end
end
