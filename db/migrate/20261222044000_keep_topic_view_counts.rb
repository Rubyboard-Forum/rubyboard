class KeepTopicViewCounts < ActiveRecord::Migration[8.1]
  def up
    add_column :topics, :view_count, :bigint, null: false, default: 0
  end

  def down
    if select_value("SELECT 1 FROM topics WHERE view_count <> 0 LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Save topic views and restore a pre-upgrade backup before downgrading."
    end

    # Rebuilding topics on SQLite can cascade deletes to bookmarks and subscriptions.
    execute "ALTER TABLE topics DROP COLUMN view_count"
  end
end
