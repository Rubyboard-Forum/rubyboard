class CreatePostThanks < ActiveRecord::Migration[8.1]
  def change
    add_column :board_settings, :post_thanks_enabled, :boolean, null: false, default: false
    create_table :post_thanks do |t|
      t.references :post, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.datetime :created_at, null: false
      t.index %i[post_id member_id], unique: true
    end
  end
end
