class CreateForumWatches < ActiveRecord::Migration[8.1]
  def up
    create_table :forum_watches do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :forum, null: false, foreign_key: { on_delete: :cascade }
      t.timestamps
      t.index %i[member_id forum_id], unique: true
    end
    remove_check_constraint :alerts, "reason IN ('mention', 'reply')"
    add_check_constraint :alerts, "reason IN ('mention', 'reply', 'new_topic')", name: "valid_alert_reason"
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Forum watch alerts already exist." if select_value("SELECT COUNT(*) FROM alerts WHERE reason = 'new_topic'").positive?
    remove_check_constraint :alerts, name: "valid_alert_reason"
    add_check_constraint :alerts, "reason IN ('mention', 'reply')"
    drop_table :forum_watches
  end
end
