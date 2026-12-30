class CreateForumBans < ActiveRecord::Migration[8.1]
  def change
    create_table :forum_bans do |t|
      t.references :forum, null: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.references :moderation_event, null: false, foreign_key: true
      t.datetime :expires_at
      t.datetime :lifted_at
      t.timestamps
      t.index [:member_id, :forum_id], unique: true
    end
  end
end
