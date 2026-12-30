class CreatePostImages < ActiveRecord::Migration[8.1]
  def change
    create_table :post_images do |t|
      t.references :post, null: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.string :alt_text, null: false, limit: 250
      t.binary :jpeg, null: false
      t.timestamps
      t.check_constraint "length(alt_text) BETWEEN 1 AND 250", name: "post_image_description"
      # PostgreSQL enforces bytea at the column boundary.
      binary = connection.adapter_name == "SQLite" ? "typeof(jpeg) = 'blob' AND length(jpeg) > 0" : "length(jpeg) > 0"
      t.check_constraint binary, name: "post_image_binary"
    end
  end
end
