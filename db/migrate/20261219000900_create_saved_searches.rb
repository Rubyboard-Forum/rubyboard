class CreateSavedSearches < ActiveRecord::Migration[8.1]
  def change
    create_table :saved_searches do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.references :forum, foreign_key: { on_delete: :cascade }
      t.text :name, null: false
      t.text :criteria, null: false
      t.timestamps
    end
  end
end
