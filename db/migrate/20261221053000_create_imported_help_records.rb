class CreateImportedHelpRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_help_records do |t|
      t.string :source, null: false, index: true
      t.string :engine, null: false
      t.string :catalog, null: false
      t.string :kind, null: false
      t.integer :origin_id, null: false
      t.text :fields, null: false
      t.timestamps
      t.index %i[catalog source kind origin_id], unique: true, name: "index_imported_help_on_original_identity"
      t.check_constraint "kind IN ('section','document') AND origin_id BETWEEN 1 AND 65535",
        name: "imported_help_valid_key"
    end
  end
end
