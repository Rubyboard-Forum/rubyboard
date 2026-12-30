class CreateForumMutes < ActiveRecord::Migration[8.1]
  def change
    create_table :forum_mutes do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :forum, null: false, foreign_key: { on_delete: :cascade }
      t.timestamps
      t.index %i[member_id forum_id], unique: true
    end
  end
end
