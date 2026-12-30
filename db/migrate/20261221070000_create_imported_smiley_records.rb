class CreateImportedSmileyRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_smiley_records do |t|
      t.string :source, null: false, index: true
      t.string :engine, null: false
      t.string :catalog, null: false
      t.string :kind, null: false
      t.integer :origin_id, null: false
      t.text :fields, null: false
      t.timestamps
      t.index %i[catalog source kind origin_id], unique: true, name: "index_imported_smiley_on_identity"
      t.check_constraint "origin_id BETWEEN 1 AND 200000 AND ((engine IN ('smf20','smf21') AND kind IN ('definition','setting')) OR " \
        "(engine = 'smf21' AND kind = 'mapping'))", name: "imported_smiley_valid_key"
    end
  end
end
