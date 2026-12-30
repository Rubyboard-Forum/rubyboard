class CreateImportedNoticeRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_notice_records do |t|
      t.string :source, null: false, index: true
      t.string :engine, null: false
      t.string :catalog, null: false
      t.string :kind, null: false
      t.integer :origin_id, null: false
      t.text :fields, null: false
      t.timestamps
      t.index %i[catalog source kind origin_id], unique: true, name: "index_imported_notice_on_identity"
      t.check_constraint "engine IN ('phpbb31','phpbb32','phpbb33') AND " \
        "((kind = 'notice' AND origin_id = 1) OR (kind = 'part' AND origin_id BETWEEN 1 AND 129))",
        name: "imported_notice_valid_key"
    end
  end
end
