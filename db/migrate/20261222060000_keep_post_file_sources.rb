class KeepPostFileSources < ActiveRecord::Migration[8.1]
  TABLES = %w[post_images post_attachments].freeze

  def up
    TABLES.each { |table| add_column table, :source_file, :text }
  end

  def down
    if TABLES.any? { |table| select_value("SELECT 1 FROM #{table} WHERE source_file IS NOT NULL LIMIT 1") }
      raise ActiveRecord::IrreversibleMigration, "Save original post file details before restoring an earlier database."
    end

    TABLES.each { |table| execute "ALTER TABLE #{table} DROP COLUMN source_file" }
  end
end
