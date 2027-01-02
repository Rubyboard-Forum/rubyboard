class KeepReplyContextAndPrivatePhotos < ActiveRecord::Migration[8.1]
  def change
    add_column :drafts, :reply_context, :text
    # Retain this number for retries. The private file itself is removed on publication.
    add_column :post_images, :draft_photo_id, :bigint

    create_table :draft_photos do |t|
      t.references :draft, foreign_key: { on_delete: :cascade }
      t.references :post_review, foreign_key: { on_delete: :cascade }
      t.text :alt_text
      t.text :encoded_data, null: false
      t.text :encoded_thumbnail
      t.integer :thumbnail_size, null: false, default: 0
      t.integer :byte_size, null: false
      t.timestamps
      t.check_constraint "(draft_id IS NULL) <> (post_review_id IS NULL)", name: :one_private_photo_parent
      t.check_constraint "byte_size BETWEEN 1 AND 5242880", name: :private_photo_size
    end
  end
end
