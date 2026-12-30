class KeepFileDownloadCounts < ActiveRecord::Migration[8.1]
  TABLES = %w[post_attachments post_images imported_mail_files draft_files].freeze

  def up
    TABLES.each do |table|
      add_column table, :download_count, :bigint, null: false, default: 0
    end
  end

  def down
    if TABLES.any? { |table| select_value("SELECT 1 FROM #{table} WHERE download_count <> 0 LIMIT 1") }
      raise ActiveRecord::IrreversibleMigration, "Save file download counts and restore a pre-upgrade backup before downgrading."
    end

    # Preserve foreign keys and dependent data on SQLite without rebuilding tables.
    TABLES.each { |table| execute "ALTER TABLE #{table} DROP COLUMN download_count" }
  end
end
