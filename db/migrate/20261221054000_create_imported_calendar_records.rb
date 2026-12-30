class CreateImportedCalendarRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_calendar_records do |t|
      t.string :source, null: false, index: true
      t.string :engine, null: false
      t.string :catalog, null: false
      t.string :kind, null: false
      t.bigint :origin_id, null: false
      t.text :fields, null: false
      t.timestamps
      t.index %i[catalog source kind origin_id], unique: true, name: "index_imported_calendar_on_original_identity"
      t.check_constraint "kind IN ('holiday','event','calendar','setting','policy') AND origin_id > 0",
        name: "imported_calendar_valid_key"
    end
  end
end
