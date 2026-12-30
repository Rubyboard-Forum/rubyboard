require "test_helper"
require_relative "../../db/migrate/20261222045000_keep_file_download_counts"

class FileDownloadUpgradeTest < ActiveSupport::TestCase
  test "rollback refuses any retained counts before removing columns and preserves all underlying files" do
    writer = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Trips")
    topic = forum.start_topic(writer, "Lake", "Swans")
    post = topic.posts.sole
    letter = ImportedMessage.create!(sender: writer, sent_copy: true, body: "Letter", expires_at: 1.day.from_now)
    draft = Draft.create!(member: writer, destination: topic, imported: true, expires_at: 1.day.from_now,
      body: "Draft", subject: "Unsent", version: SecureRandom.hex(16), submission_key: SecureRandom.uuid)
    rows = [PostAttachment.hold!(post, "notes.txt", "Notes"),
      PostImage.create!(member: writer, post: post, jpeg: "JPEG".b, alt_text: "View"),
      ImportedMailFile.hold!(message: letter, name: "letter.txt", bytes: "Letter notes"),
      DraftFile.hold!(draft: draft, name: "draft.txt", bytes: "Draft notes")]
    snapshot = rows.map(&:attributes)
    migration = KeepFileDownloadCounts.new
    ApplicationRecord.with_connection do |db|
      migration.suppress_messages do
        rows.last.update_column(:download_count, 1)
        assert_raises(ActiveRecord::IrreversibleMigration) { migration.exec_migration(db, :down) }
        assert KeepFileDownloadCounts::TABLES.all? { |table| db.column_exists?(table, :download_count) }
        assert_equal 1, rows.last.reload.download_count
        rows.last.update_column(:download_count, 0)
        migration.exec_migration(db, :down)
        assert KeepFileDownloadCounts::TABLES.none? { |table| db.column_exists?(table, :download_count) }
        migration.exec_migration(db, :up)
        # Re-adding an older column after newer ones changes SELECT * order.
        # Discard SQLite's prepared statements before reading and on rollback.
        db.clear_cache!
        assert_equal snapshot, rows.map { |row| row.reload.attributes }
      ensure
        db.clear_cache!
      end
    end
  end
end
