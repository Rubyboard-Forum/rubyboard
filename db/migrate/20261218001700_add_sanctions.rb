class AddSanctions < ActiveRecord::Migration[8.1]
  def up
    add_column :members, :suspended_until, :datetime
    add_column :forums, :slow_mode_seconds, :integer, null: false, default: 0

    # Receipts survive post removal. Keep the original forum for the cooldown
    # even when moderators move a topic to a different board.
    add_column :submissions, :source_forum_id, :integer
    execute <<~SQL
      UPDATE submissions SET source_forum_id = CASE destination_type
        WHEN 'Forum' THEN destination_id
        WHEN 'Topic' THEN (SELECT forum_id FROM topics WHERE topics.id = submissions.destination_id)
      END
    SQL
    add_index :submissions, %i[member_id source_forum_id created_at], name: "recent_forum_submissions"

    create_table :sanctions do |t|
      t.references :member, null: false, foreign_key: true, index: false
      t.references :actor, null: false, foreign_key: { to_table: :members }
      t.string :kind, null: false
      t.text :reason, null: false
      t.datetime :expires_at
      t.timestamps
      t.index %i[member_id id]
      t.check_constraint "(kind = 'suspend' AND expires_at IS NOT NULL) OR " \
        "(kind IN ('ban', 'lift') AND expires_at IS NULL)", name: "valid_sanction_kind"
    end
  end

  def down
    # Never silently turn a temporary restriction into a permanent one or
    # discard the owners' private history during a downgrade.
    if connection.select_value("SELECT 1 FROM sanctions LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Restore a matching backup to retain the sanctions history."
    end

    drop_table :sanctions
    remove_index :submissions, name: "recent_forum_submissions"
    execute "ALTER TABLE submissions DROP COLUMN source_forum_id"
    execute "ALTER TABLE forums DROP COLUMN slow_mode_seconds"
    execute "ALTER TABLE members DROP COLUMN suspended_until"
  end
end
