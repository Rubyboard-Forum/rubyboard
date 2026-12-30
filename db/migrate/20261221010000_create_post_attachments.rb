class CreatePostAttachments < ActiveRecord::Migration[8.1]
  def change
    create_table :post_attachments do |t|
      t.references :post, null: false, foreign_key: { on_delete: :cascade }
      t.string :name, null: false
      t.integer :byte_size, null: false
      t.string :sha256, null: false
      t.binary :payload, null: false
      t.datetime :released_at
      t.integer :lock_version, default: 0, null: false
      t.timestamps
      t.index [:released_at, :id]
    end
  end
end
