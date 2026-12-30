class CreateImportedActivityRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_activity_records do |t|
      t.string :source, null: false, index: true
      t.string :engine, null: false
      t.string :catalog, null: false
      t.string :kind, null: false
      t.bigint :origin_id, null: false
      t.text :fields, null: false
      t.timestamps
      t.index %i[catalog source kind origin_id], unique: true, name: "index_imported_activity_on_original_identity"
      t.check_constraint "origin_id > 0 AND ((kind = 'daily' AND engine IN ('smf20','smf21')) OR " \
        "(kind = 'totals' AND engine = 'mybb18'))", name: "imported_activity_valid_key"
    end
  end
end
