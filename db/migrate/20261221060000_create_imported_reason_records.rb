class CreateImportedReasonRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_reason_records do |t|
      t.string :source, null: false, index: true
      t.string :engine, null: false
      t.string :catalog, null: false
      t.string :kind, null: false
      t.bigint :origin_id, null: false
      t.text :fields, null: false
      t.timestamps
      t.index %i[catalog source kind origin_id], unique: true, name: "index_imported_reason_on_identity"
      t.check_constraint "origin_id >= 0 AND ((kind = 'reason' AND engine IN ('mybb18','rubyboard')) " \
        "OR (kind IN ('reason','description') AND engine IN ('phpbb30','phpbb31','phpbb32','phpbb33')))",
        name: "imported_reason_valid_key"
    end
  end
end
