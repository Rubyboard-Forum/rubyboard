require "test_helper"
require_relative "../../ops/rehearsal/upgrade"

class UpgradeRehearsalTest < ActiveSupport::TestCase
  # The full offline rehearsal starts a separate process for each stage.
  # Check its old-schema substitutions here so ordinary refactors that
  # invalidate one of them fail during the normal test suite too.
  test "the disposable baseline only uses columns available in its migrations" do
    Dir.mktmpdir("board-baseline-") do |dir|
      root = Pathname.new(dir)
      FileUtils.cp_r(Rails.root.join("app"), root)
      path = root.join("app/models/post_image.rb")
      assert_includes path.read, ":download_count)"
      index = root.join("app/models/post_search/sqlite_index.rb")
      assert_includes index.read, "UPDATE OF body, subject, topic_id"
      Board::UpgradeRehearsal.new.send(:adapt_baseline, root)
      refute_includes path.read, ":download_count)"
      assert_includes path.read, "def download_count = 0"
      assert_includes path.read, "scope :descriptions"
      assert_includes index.read, "UPDATE OF body, topic_id"
      refute_includes index.read, "NEW.subject"
      assert_includes Rails.root.join("app/models/post_search/sqlite_index.rb").read, "NEW.subject"
      refute_includes root.join("app/views/sessions/new.html.erb").read, "ArchiveIdentity.pending"
      assert_includes Rails.root.join("app/models/post_image.rb").read, ":download_count)"
    end
  end
end
