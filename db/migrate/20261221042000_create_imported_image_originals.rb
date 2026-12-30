class CreateImportedImageOriginals < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_image_originals do |t|
      t.references :post_image, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.references :avatar, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.integer :byte_size, null: false
      t.text :sha256, null: false
      t.text :binding_digest, null: false
      t.text :encoded_data, null: false
      t.timestamps

      t.check_constraint "(post_image_id IS NULL) != (avatar_id IS NULL)", name: "one_original_image_parent"
      t.check_constraint "byte_size BETWEEN 1 AND 5242880", name: "original_image_size"
    end
  end
end
