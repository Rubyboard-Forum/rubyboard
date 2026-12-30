class CreateImportedInboxRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_inbox_records do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.references :peer, foreign_key: { to_table: :members, on_delete: :cascade }
      t.string :source, null: false, index: true
      t.string :engine, null: false
      t.string :catalog, null: false
      t.string :kind, null: false
      t.integer :origin_id, null: false
      t.text :fields, null: false
      t.timestamps
      t.index %i[catalog origin_id], unique: true
      t.check_constraint "origin_id > 0 AND (" \
        "(kind = 'rule' AND engine IN ('phpbb30','phpbb31','phpbb32','phpbb33','smf20','smf21') AND peer_id IS NULL) OR " \
        "(kind = 'buddy_request' AND engine = 'mybb18' AND peer_id IS NOT NULL AND member_id <> peer_id))",
        name: "imported_inbox_participants"
    end
  end
end
