require "base64"
require "active_support/security_utils"

module Staging
  # The only supported listener is Puma terminating TLS on IPv4 loopback.
  # Check the raw socket details, before forwarded headers or asset dispatch.
  class Gate
    def initialize(app, instance)
      @app = app
      @host = "127.0.0.1:#{instance.port}"
      @auth = "Basic " + Base64.strict_encode64("pilot:#{instance.secret('gate', 24)}")
    end

    def call(env)
      headers = { "cache-control" => "no-store", "x-robots-tag" => "noindex, nofollow" }
      return [403, headers, []] unless env["REMOTE_ADDR"] == "127.0.0.1" &&
        env["HTTPS"] == "https" && env["HTTP_HOST"] == @host
      return [403, headers, []] if env.keys.any? { |k| k.match?(/\AHTTP_(?:X_FORWARDED|FORWARDED|X_REAL_IP|CLIENT_IP)/) }

      auth = env.delete("HTTP_AUTHORIZATION").to_s
      unless ActiveSupport::SecurityUtils.secure_compare(auth, @auth)
        return [401, headers.merge("www-authenticate" => 'Basic realm="RubyBoard staging"'), []]
      end

      # Only the two upload endpoints need room for a 5 MiB multipart file.
      upload = env["REQUEST_METHOD"] == "POST" && env["PATH_INFO"].to_s.match?(%r{\A/(?:profile/avatar|posts/[0-9]+/images)\z})
      limit = upload ? 6 * 1024 * 1024 : 512 * 1024
      return [413, headers, []] if env["CONTENT_LENGTH"].to_i > limit

      env["rubyboard.staging"] = true
      status, response_headers, body = @app.call(env)
      [status, response_headers.merge(headers), body]
    end
  end
end
