class CreateConversationPreferences < ActiveRecord::Migration[8.1]
  def change
    create_table :conversation_archives do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :peer, null: false, foreign_key: { to_table: :members, on_delete: :cascade }
      t.timestamps
      t.index %i[member_id peer_id], unique: true
      t.check_constraint "member_id <> peer_id", name: "conversation_archive_pair"
    end
    create_table :member_ignores do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :ignored, null: false, foreign_key: { to_table: :members, on_delete: :cascade }
      t.timestamps
      t.index %i[member_id ignored_id], unique: true
      t.check_constraint "member_id <> ignored_id", name: "member_ignore_pair"
    end
  end
end
