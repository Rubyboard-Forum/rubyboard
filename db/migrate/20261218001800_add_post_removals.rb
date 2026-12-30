class AddPostRemovals < ActiveRecord::Migration[8.1]
  def up
    create_table :moderation_events do |t|
      t.references :actor, null: false, foreign_key: { to_table: :members }
      t.references :forum, null: false, foreign_key: true
      t.references :related_forum, foreign_key: { to_table: :forums }
      t.string :action, null: false
      t.string :target_type, null: false
      t.integer :target_id, null: false
      t.text :reason, null: false
      t.datetime :created_at, null: false
      t.index [:target_type, :target_id]
    end
    add_column :posts, :removed_at, :datetime
    # SQLite can add a nullable reference in place. Rebuilding posts to
    # add a foreign key would cascade deletion of alerts and edit history.
    type = connection.adapter_name == "PostgreSQL" ? "BIGINT" : "INTEGER"
    execute "ALTER TABLE posts ADD COLUMN removal_event_id #{type} REFERENCES moderation_events(id)"
    add_index :posts, :removal_event_id
    add_index :posts, :topic_id, where: "removed_at IS NOT NULL", name: "hidden_posts_by_topic"
    reset_search_triggers
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Restore hidden posts first." if select_value("SELECT COUNT(*) FROM posts WHERE removed_at IS NOT NULL").positive?
    reset_search_triggers
    remove_index :posts, name: "hidden_posts_by_topic"
    remove_index :posts, :removal_event_id
    execute "ALTER TABLE posts DROP COLUMN removal_event_id"
    execute "ALTER TABLE posts DROP COLUMN removed_at"
    drop_table :moderation_events
  end

  private

  # Existing installations may have the old four triggers. Rebuild them
  # lazily on the next search or moderation operation, as after schema load.
  def reset_search_triggers
    return unless connection.adapter_name == "SQLite"

    execute "DROP TRIGGER IF EXISTS index_new_post"
    execute "DROP TRIGGER IF EXISTS index_changed_post"
    execute "DROP TRIGGER IF EXISTS unindex_deleted_post"
    execute "DROP TRIGGER IF EXISTS index_changed_topic_title"
  end
end
