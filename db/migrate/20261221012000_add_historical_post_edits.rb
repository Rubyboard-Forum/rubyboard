class AddHistoricalPostEdits < ActiveRecord::Migration[8.1]
  def change
    add_column :posts, :last_edited_at, :datetime
    add_reference :post_revisions, :editor, foreign_key: { to_table: :members }
    create_table :historical_post_edits do |t|
      t.references :post, null: false, foreign_key: true
      t.references :editor, foreign_key: { to_table: :members }
      t.datetime :edited_at, null: false
      t.integer :edit_count, null: false
      t.text :reason
      t.check_constraint "edit_count >= 1", name: "positive_historical_edit_count"
    end

    reversible do |direction|
      direction.up do
        execute <<~SQL
          UPDATE posts SET last_edited_at = (
            SELECT MAX(created_at) FROM post_revisions WHERE post_revisions.post_id = posts.id
          ) WHERE EXISTS (SELECT 1 FROM post_revisions WHERE post_revisions.post_id = posts.id)
        SQL
      end
    end
  end
end
