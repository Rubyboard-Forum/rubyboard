require "test_helper"
require_relative "../../db/migrate/20261222060000_keep_post_file_sources"

class PostFileSourceUpgradeTest < ActiveSupport::TestCase
  test "downgrade refuses each kind of private metadata without dropping any columns" do
    member = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Trips")
    post = forum.start_topic(member, "Lake", "Swans").posts.sole
    original = { "uploaded" => 0 }
    image = PostImage.create!(member: member, post: post, jpeg: "JPEG".b, alt_text: "View")
    file = PostAttachment.hold!(post, "notes.txt", "Notes")
    migration = KeepPostFileSources.new
    ApplicationRecord.with_connection do |db|
      migration.suppress_messages do
        [image, file].each do |record|
          scope = record.class.where(id: record.id)
          scope.update_all(source_file: original)
          assert_raises(ActiveRecord::IrreversibleMigration) { migration.exec_migration(db, :down) }
          assert KeepPostFileSources::TABLES.all? { |table| db.column_exists?(table, :source_file) }
          assert_equal original, record.reload.source_file
          scope.update_all(source_file: nil)
        end
        migration.exec_migration(db, :down)
        assert KeepPostFileSources::TABLES.none? { |table| db.column_exists?(table, :source_file) }
        migration.exec_migration(db, :up)
        # Re-adding an older column after newer ones changes SELECT * order.
        # Discard SQLite's prepared statements before reading and on rollback.
        db.clear_cache!
        assert_equal "JPEG".b, image.reload.jpeg
        assert_equal "Notes", file.reload.verified_bytes
        assert_nil file.source_file
        assert_nil image.source_file
      ensure
        db.clear_cache!
      end
    end
  end
end
