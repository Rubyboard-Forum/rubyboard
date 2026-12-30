require "test_helper"
require "open3"
require "stringio"
require_relative "../../ops/board/instance"
require_relative "../../ops/board/installer"

class GuidedInstallTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("guided-install"))
    @env = {
      "HOME" => @root.to_s, "PATH" => "#{File.dirname(Gem.ruby)}:#{ENV.fetch('PATH')}",
      "BUNDLE_PATH" => Bundler.settings[:path], "RUBYOPT" => nil,
      "BUNDLER_SETUP" => nil, "BUNDLE_GEMFILE" => nil,
      "RUBYBOARD_HOST" => nil, "RUBYBOARD_DATA" => nil, "RUBYBOARD_REGISTRATION" => nil,
      "RUBYBOARD_DATABASE" => nil, "RUBYBOARD_DATABASE_URL" => nil,
      "RUBYBOARD_SMTP_HOST" => nil, "DATABASE_URL" => nil, "PRIMARY_DATABASE_URL" => nil
    }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "help, declined confirmation, EOF and invalid choices leave the target untouched" do
    output, status = command("bin/install", "--help")
    assert status.success?, output
    assert_includes output, "--check"

    arguments = ["--host", "https://Club.Example.Test/", "--data", @root.join("future/board").to_s,
      "--database", "sqlite", "--empty"]
    ["no\n", ""].each do |answer|
      output, status = command("bin/install", *arguments, input: answer)
      assert status.success?, output
      assert_includes output, "https://club.example.test"
      assert_includes output, "Cancelled"
      assert_empty @root.children
    end
    %w[http://club.example.test https://club.example.test:443 https://club.example.test/setup].each do |host|
      output, status = command("bin/install", "--yes", "--host", host)
      assert_not status.success?
      assert_includes output, "DNS hostname"
      assert_empty @root.children
    end
  end

  test "check exercises a new data location without creating it" do
    output, status = command("bin/install", "--check", "--host", "club.example.test", "--database", "sqlite",
      env: default_gem_environment)
    assert status.success?, output
    assert_includes output, "FTS5"
    assert_includes output, "No board created"
    assert_empty @root.children
  end

  test "check reports missing locked gems without installing them" do
    env = default_gem_environment.merge("BUNDLE_PATH" => @root.join("missing-gems").to_s,
      "BUNDLE_APP_CONFIG" => @root.join("bundle-config").to_s)
    output, status = command("bin/install", "--check", "--host", "club.example.test", "--database", "sqlite", env: env)
    assert_not status.success?
    assert_includes output, "Locked gems are missing"
    assert_empty @root.children
  end

  test "a noninteractive install starts empty and closed with private saved settings" do
    output, status = command("bin/install", "--yes", "--host", "https://Club.Example.Test/", "--database", "sqlite", "--empty",
      env: default_gem_environment)
    assert status.success?, output
    assert_includes output, "bin/board serve"
    assert_not_includes output, "One-time setup code ("

    data = @root.join(".local/share/rubyboard/board")
    assert_equal "club.example.test\n", data.join("host").read
    assert_equal "sqlite\n", data.join("database").read
    assert_equal 0o700, data.stat.mode & 0o777
    assert_equal 0o600, data.join("host").stat.mode & 0o777
    SQLite3::Database.open(data.join("board.sqlite3").to_s, readonly: true) do |db|
      assert_equal 0, db.get_first_value("SELECT count(*) FROM categories")
      assert_equal 0, db.get_first_value("SELECT count(*) FROM owner_setups")
    end

    output, status = command("bin/board", "status", env: default_gem_environment)
    assert status.success?, output
    assert_equal "closed", JSON.parse(output).fetch("registration")
    output, status = command("bin/board", "--database", "postgresql", "status")
    assert_not status.success?
    assert_includes output, "differs from the installed backend"
    data.join("database").unlink
    output, status = command("bin/board", "status")
    assert status.success?, output
    assert_equal "closed", JSON.parse(output).fetch("registration")
    output, status = command("bin/board", "--data", data.to_s, "token")
    assert_not status.success?
    assert_includes output, "private terminal"
    assert_not_includes output, "One-time setup code"

    output, status = command("bin/install", "--yes", "--host", "other.example.test", "--database", "sqlite")
    assert_not status.success?
    assert_includes output, "File exists"
    assert_equal "club.example.test\n", data.join("host").read
  end

  test "new installations require PostgreSQL unless SQLite is explicitly selected" do
    output, status = command("bin/install", "--yes", "--host", "club.example.test")
    assert_not status.success?
    assert_includes output, "RUBYBOARD_DATABASE_URL"
    assert_empty @root.children

    unsafe = "mysql://rubyboard:do-not-print@example.test/club"
    output, status = command("bin/install", "--yes", "--host", "club.example.test",
      env: { "RUBYBOARD_DATABASE_URL" => unsafe })
    assert_not status.success?
    assert_includes output, "PostgreSQL URI"
    assert_not_includes output, "do-not-print"
    assert_empty @root.children
  end

  test "the local socket shortcut is explicit and still requires installation confirmation" do
    input = StringIO.new("\n\n\n\nno\n")
    input.define_singleton_method(:tty?) { true }
    input.define_singleton_method(:noecho) { |&read| read.call(self) }
    output = StringIO.new
    env = ENV.to_h
    begin
      %w[RUBYBOARD_DATABASE RUBYBOARD_DATABASE_URL RUBYBOARD_HOST RUBYBOARD_DATA DATABASE_URL PRIMARY_DATABASE_URL].each { |k| ENV.delete(k) }
      Board::Installer.new(input: input, output: output).run(["--host", "club.example.test", "--data", @root.join("board").to_s])
    ensure
      ENV.replace(env)
    end
    assert_includes output.string, "Press Enter for postgresql:///rubyboard"
    assert_includes output.string, "Local socket, database rubyboard"
    assert_includes output.string, "Cancelled"
    assert_empty @root.children
  end

  test "the terminal disables echo before showing each URI prompt" do
    output = StringIO.new
    input = StringIO.new("postgresql://db.example.test\npostgresql:///board_test\n")
    previous_prompts = []
    input.define_singleton_method(:tty?) { true }
    input.define_singleton_method(:noecho) do |&read|
      previous_prompts << output.string.scan("PostgreSQL URI (hidden):").length
      read.call(self)
    end

    installer = Board::Installer.new(input: input, output: output)
    assert_equal "postgresql:///board_test", installer.send(:postgres_url)
    assert_equal [0, 1], previous_prompts
    assert_includes output.string, "including the database name"
    assert_not_includes output.string, "db.example.test"
  end

  test "Kamal setup requires the configured data mount and a private terminal" do
    env = { "RUBYBOARD_KAMAL_HEALTHCHECK" => "1", "RUBYBOARD_HOST" => "club.example.test" }
    output, status = command("bin/board", "kamal-init", env: env)
    refute status.success?
    assert_includes output, "mounted at /data"

    env["RUBYBOARD_DATA"] = "/data/board"
    output, status = command("bin/board", "kamal-init", env: env)
    refute status.success?
    assert_includes output, "private terminal"
    refute_includes output, "PostgreSQL URI"

    output, status = command("bin/board", "--empty", "kamal-init", env: env)
    refute status.success?
    assert_includes output, "Usage:"
    assert_empty @root.children
  end

  test "saved hostname refuses writable, hardlinked, symlinked and malformed files" do
    instance = Board::Instance.new(@root.join("board")).provision!
    path = instance.dir.join("host")
    assert_nil instance.saved_host
    instance.save_host!("club.example.test")
    assert_equal "club.example.test", instance.saved_host
    path.chmod(0o622)
    assert_raises(RuntimeError) { instance.saved_host }
    path.chmod(0o600)
    link = @root.join("link")
    File.link(path, link)
    assert_raises(RuntimeError) { instance.saved_host }
    link.unlink
    path.write("RUBYBOARD_HOST=club.example.test\n")
    assert_raises(RuntimeError) { instance.saved_host }
    path.rename(link)
    path.make_symlink(link)
    assert_raises(RuntimeError) { instance.saved_host }
  end

  private

  def default_gem_environment
    return {} unless @env["BUNDLE_PATH"]

    # Keep Ruby's default gems visible, with the locked gems available only after Bundler boots.
    gem_home = @root.join("ruby-default-gems").to_s
    { "GEM_HOME" => gem_home, "GEM_PATH" => gem_home }
  end

  def command(*arguments, input: "", env: {})
    output, error, status = Open3.capture3(@env.merge(env), *arguments, stdin_data: input)
    [output + error, status]
  end
end
