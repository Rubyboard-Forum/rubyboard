class CreateImportedRanks < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_ranks do |t|
      t.string :source, null: false
      t.integer :original_id, null: false
      t.string :label, null: false
      t.integer :minimum_posts
      t.integer :stars, null: false, default: 0
      t.string :image, null: false, default: ""
      t.references :rank, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.index %i[source original_id], unique: true
    end

    create_table :imported_rank_holders do |t|
      t.references :imported_rank, null: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
    end
  end
end
