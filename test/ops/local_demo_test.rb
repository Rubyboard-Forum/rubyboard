require "test_helper"
require "open3"

class LocalDemoTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("local-demo-test"))
    @env = {
      "TMPDIR" => @root.to_s, "BUNDLE_PATH" => Bundler.settings[:path], "RUBYOPT" => nil,
      "BUNDLER_SETUP" => nil, "BUNDLE_GEMFILE" => nil,
      "RAILS_ENV" => "production", "RACK_ENV" => "production", "PORT" => "3000", "RUBYBOARD_BIND" => "0.0.0.0",
      "RUBYBOARD_REGISTRATION" => "closed", "RUBYBOARD_DATA" => @root.join("real-board").to_s,
      "DATABASE_URL" => "sqlite3:#{@root.join('other.sqlite3')}"
    }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "help and invalid ports exit before preparing a tour" do
    output, status = command("bin/demo", "--help")
    assert status.success?, output
    assert_includes output, "127.0.0.1"
    assert_includes output, "--yes"

    output, status = command("bin/demo", "--port", "65536")
    assert_not status.success?
    assert_includes output, "Choose a port"
    assert_empty @root.children
  end

  test "missing gems require approval before constructing a workspace or downloading" do
    env = @env.merge("BUNDLE_PATH" => @root.join("missing-gems").to_s,
      "BUNDLE_APP_CONFIG" => @root.join("bundle-config").to_s)
    ["no\n", ""].each do |input|
      output, status = command("bin/demo", env: env, input: input)
      assert status.success?, output
      assert_includes output, "Download them"
      assert_includes output, "Cancelled"
      assert_empty @root.children
    end
  end

  test "the disposable development runtime ignores production settings and seeds login-disabled fixtures" do
    output, status = command(Gem.ruby, "-e", <<~'RUBY')
      require_relative "ops/board/demo"

      class DemoProbe < Board::Demo
        def rails(workspace, *arguments)
          return super unless arguments.first == "server"
          raise "Unexpected server options" unless arguments == %w[server -b 127.0.0.1 -p 3418]
          raise "Unexpected data" if workspace.join("storage/development.sqlite3").exist? ||
            workspace.join("config/environments/production.rb").exist? || workspace.join("config/puma.rb").exist?
          raise "Workspace is not private" unless (workspace.stat.mode & 0o077).zero?
          super(workspace, "runner", <<~'PROBE')
            raise "Wrong environment" unless Rails.env.development?
            raise "Inherited override" if ENV["DATABASE_URL"] || ENV["RUBYBOARD_DATA"] || ENV["RUBYBOARD_BIND"]
            raise "Unexpected database" unless ActiveRecord::Base.connection_db_config.database == "storage/demo.sqlite3"
            raise "Unexpected registration settings" unless RegistrationSetting.current == "open"
            raise "Missing sample content" unless Topic.exists?(title: "What are you working on?")
            raise "Unexpected login credentials" if Member.where.not(password_digest: nil).exists?
            puts "Synthetic preview verified."
          PROBE
        end
      end

      DemoProbe.new.run(%w[--port 3418])
    RUBY
    assert status.success?, output
    assert_includes output, "Synthetic preview verified"
    assert_includes output, "http://127.0.0.1:3418/local-inbox"
    assert_includes output, "preview was discarded"
    assert_empty @root.children
  end

  private

  def command(*arguments, env: @env, input: "")
    output, error, status = Open3.capture3(env, *arguments, stdin_data: input)
    [output + error, status]
  end
end
