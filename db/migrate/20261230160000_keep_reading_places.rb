class KeepReadingPlaces < ActiveRecord::Migration[8.1]
  def change
    # Invalidate read reports from old tabs after an explicit rewind.
    add_column :read_marks, :revision, :integer, null: false, default: 0

    add_reference :topic_follows, :bookmark_post, foreign_key: { to_table: :posts, on_delete: :nullify }
    create_table :saved_posts do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :post, null: false, foreign_key: { on_delete: :cascade }
      t.datetime :created_at, null: false
      t.index %i[member_id post_id], unique: true
      t.index %i[member_id id]
    end
  end
end
