class CreateForumArtworks < ActiveRecord::Migration[8.1]
  def change
    create_table :forum_artworks do |t|
      t.string :source, null: false
      t.string :kind, null: false
      t.integer :original_id, null: false
      t.references :forum, foreign_key: { on_delete: :cascade }
      t.string :label, null: false
      t.json :codes, null: false
      t.integer :position, null: false
      t.integer :picker_row, null: false
      t.boolean :visible, null: false
      t.boolean :popup, null: false, default: false
      t.string :smiley_set
      t.text :encoded_original, null: false
      t.integer :byte_size, null: false
      t.binary :preview, null: false
      t.datetime :enabled_at
      t.index %i[source kind original_id], unique: true
      t.index %i[kind enabled_at]
    end

    create_table :forum_artwork_variants do |t|
      t.references :forum_artwork, null: false, foreign_key: { on_delete: :cascade }
      t.string :smiley_set, null: false
      t.text :encoded_original, null: false
      t.integer :byte_size, null: false
      t.index %i[forum_artwork_id smiley_set], unique: true
    end

    create_table :forum_artwork_links do |t|
      t.references :forum_artwork, null: false, foreign_key: { on_delete: :cascade }
      t.references :topic, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.references :post, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.check_constraint "(topic_id IS NULL) != (post_id IS NULL)", name: "one_artwork_target"
    end
  end
end
