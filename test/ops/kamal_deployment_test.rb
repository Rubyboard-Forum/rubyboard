require "test_helper"
require "open3"
require "yaml"

class KamalDeploymentTest < ActiveSupport::TestCase
  test "the example exposes only the intended HTTPS hostname and keeps app data on the host" do
    settings = YAML.safe_load_file(Rails.root.join("ops/examples/kamal/deploy.yml.example"), aliases: true)
    proxy = settings.fetch("proxy")
    environment = settings.fetch("env").fetch("clear")
    options = settings.dig("servers", "web", "options")
    assert_equal environment.fetch("RUBYBOARD_HOST"), proxy.fetch("host")
    assert_equal true, proxy.fetch("ssl")
    assert_equal false, proxy.fetch("forward_headers")
    assert_equal 3000, proxy.fetch("app_port")
    assert_equal ["/srv/rubyboard:/data"], settings.fetch("volumes")
    assert_equal "/data/board", environment.fetch("RUBYBOARD_DATA")
    assert_equal true, options.fetch("read-only")
    refute options.key?("publish")
    refute environment.key?("RUBYBOARD_DATABASE_URL")
  end

  test "the private readiness probe checks the database without changing public routes" do
    Dir.mktmpdir("rubyboard-kamal") do |root|
      env = {
        "PATH" => "#{File.dirname(Gem.ruby)}:#{ENV.fetch('PATH')}",
        "RUBYOPT" => nil, "BUNDLER_SETUP" => nil, "BUNDLE_GEMFILE" => nil, "BUNDLE_PATH" => Bundler.settings[:path],
        "RUBYBOARD_HOST" => "forum.example.test", "RUBYBOARD_DATA" => File.join(root, "board"),
        "RUBYBOARD_DATABASE" => "sqlite", "RUBYBOARD_DATABASE_URL" => nil,
        "RUBYBOARD_REGISTRATION" => nil, "RUBYBOARD_SMTP_HOST" => nil, "RUBYBOARD_ADDONS" => nil,
        "DATABASE_URL" => nil, "PRIMARY_DATABASE_URL" => nil
      }

      output, status = Open3.capture2e(env, "bin/board", "--guided", "--empty", "init")
      assert status.success?, output
      production = env.merge("RAILS_ENV" => "production", "RACK_ENV" => "production", "RUBYBOARD_RUNTIME" => "board")

      ["1", nil].each do |enabled|
        output, status = Open3.capture2e(production.merge("RUBYBOARD_KAMAL_HEALTHCHECK" => enabled), Gem.ruby, "-e", <<~'RUBY')
          require_relative "config/boot"
          require "rack"
          request = Rack::MockRequest.new(Rack::Builder.parse_file("config.ru"))
          readiness = "http://012345abcdef:3000/_rubyboard/ready"
          container_host = { "HTTP_HOST" => "012345abcdef:3000" }
          public_host = { "HTTP_HOST" => "forum.example.test" }
          proxied = public_host.merge("HTTP_X_FORWARDED_PROTO" => "https")
          enabled = ENV["RUBYBOARD_KAMAL_HEALTHCHECK"] == "1"
          result = request.get(readiness, container_host)
          abort "Unexpected readiness status #{result.status}" unless result.status == (enabled ? 200 : 403)
          abort "Readiness leaked a response body" if enabled && !result.body.empty?
          abort "Probe accepts POST" unless request.post(readiness, container_host).status == 403
          abort "Probe accepts public traffic" unless request.get("/_rubyboard/ready", proxied).status == 404
          abort "Alternate host reached the app" unless request.get("https://unknown.example.test/up",
            "HTTP_HOST" => "unknown.example.test").status == 403
          abort "Public HTTP skipped redirect" unless request.get("/up", public_host).redirect?
          abort "Proxied TLS health failed" unless request.get("/up", proxied).status == 200
          if enabled
            BoardSetting.define_singleton_method(:limit) { |*| raise ActiveRecord::ConnectionNotEstablished }
            abort "Probe ignored database failure" unless request.get(readiness, container_host).status == 503
          end
        RUBY
        assert status.success?, output
      end
    end
  end
end
