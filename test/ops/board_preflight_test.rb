require "test_helper"
require "open3"

class BoardPreflightTest < ActiveSupport::TestCase
  def run_check(target, host: "club.example.test")
    env = { "RUBYBOARD_HOST" => host, "RUBYBOARD_DATA" => target.to_s,
      "RUBYBOARD_DATABASE" => "sqlite", "RUBYBOARD_DATABASE_URL" => nil,
      "RUBYBOARD_REGISTRATION" => nil, "DATABASE_URL" => nil, "PRIMARY_DATABASE_URL" => nil }
    Open3.capture2e(env, "bin/board", "preflight")
  end

  test "a dry run leaves no installation files or secrets" do
    Dir.mktmpdir do |root|
      output, status = run_check(File.join(root, "future", "board"))
      assert status.success?, output
      assert_includes output, "FTS5"
      assert_not_includes output, "setup code"
      assert_empty Dir.children(root)
    end
  end

  test "preflight rejects bad hosts, existing paths and symlinked locations" do
    Dir.mktmpdir do |root|
      folder = File.join(root, "existing")
      Dir.mkdir(folder)
      link = File.join(root, "shortcut")
      File.symlink(folder, link)
      [[folder, "unused"], [File.join(link, "child"), "symlinks"]].each do |target, message|
        output, status = run_check(target)
        assert_not status.success?
        assert_includes output, message
      end
      output, status = run_check(File.join(root, "new"), host: "http://example.test")
      assert_not status.success?
      assert_includes output, "RUBYBOARD_HOST"
      assert_empty Dir.children(folder)
    end
  end
end
