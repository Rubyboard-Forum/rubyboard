class CreatePostReviews < ActiveRecord::Migration[8.1]
  def change
    create_table :post_reviews do |t|
      t.references :forum, null: false, foreign_key: true
      t.references :member, null: false, foreign_key: true
      t.references :reviewer, foreign_key: { to_table: :members }
      t.integer :topic_id, index: true
      t.integer :post_id
      t.string :submission_key, null: false
      t.text :payload
      t.string :decision
      t.text :reason
      t.timestamps
      t.index [:member_id, :submission_key], unique: true
      t.index :member_id, where: "decision IS NULL", name: "one_pending_first_post", unique: true
      t.check_constraint "decision IS NULL OR decision IN ('approved','declined')", name: "valid_review_decision"
    end
  end
end
