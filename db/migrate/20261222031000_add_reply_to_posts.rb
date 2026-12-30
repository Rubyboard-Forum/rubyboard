class AddReplyToPosts < ActiveRecord::Migration[8.1]
  def up
    # Keep SQLite's post search triggers and dependent rows intact.
    type = connection.adapter_name == "PostgreSQL" ? "BIGINT" : "INTEGER"
    execute "ALTER TABLE posts ADD COLUMN reply_to_id #{type} REFERENCES posts(id) ON DELETE SET NULL"
    add_index :posts, :reply_to_id
  end

  def down
    if select_value("SELECT 1 FROM posts WHERE reply_to_id IS NOT NULL LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Export the reply links before restoring an earlier database."
    end
    return remove_column(:posts, :reply_to_id) if connection.adapter_name == "PostgreSQL"

    # Schema loads can generate a separate, table-level constraint. Avoid
    # rebuilding the posts table and dropping its search triggers and links.
    ddl = select_value("SELECT sql FROM sqlite_schema WHERE type='table' AND name='posts'")
    unless ddl.match?(/reply_to_id (?:INTEGER|BIGINT) REFERENCES posts\(id\)/i)
      raise ActiveRecord::IrreversibleMigration, "Restore the earlier database backup to roll back this schema."
    end
    remove_index :posts, :reply_to_id
    execute "ALTER TABLE posts DROP COLUMN reply_to_id"
  end
end
