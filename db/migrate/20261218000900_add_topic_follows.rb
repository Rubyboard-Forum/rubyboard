class AddTopicFollows < ActiveRecord::Migration[8.1]
  def change
    create_table :topic_follows do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :topic, null: false, foreign_key: { on_delete: :cascade }
      t.string :kind, null: false
      t.timestamps
      t.index %i[member_id kind topic_id], unique: true
      t.check_constraint "kind IN ('subscription', 'bookmark')"
    end

    create_table :alerts do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :post, null: false, foreign_key: { on_delete: :cascade }
      t.string :reason, null: false
      t.datetime :read_at
      t.timestamps
      t.index %i[member_id post_id], unique: true
      t.index %i[member_id read_at]
      t.check_constraint "reason IN ('mention', 'reply')"
    end
  end
end
