class AddSubjectToPosts < ActiveRecord::Migration[8.1]
  def up
    add_column :posts, :subject, :string, limit: 255
    refresh_post_triggers
  end

  def down
    if select_value("SELECT 1 FROM posts WHERE subject IS NOT NULL LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Export the individual post subjects before restoring an earlier database."
    end
    refresh_post_triggers
    execute "ALTER TABLE posts DROP COLUMN subject"
  end

  private

  # PostSearch replaces missing triggers and repopulates the index on first use.
  def refresh_post_triggers
    return unless connection.adapter_name == "SQLite"

    execute "DROP TRIGGER IF EXISTS index_new_post"
    execute "DROP TRIGGER IF EXISTS index_changed_post"
  end
end
