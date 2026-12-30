class CreateMemberNotes < ActiveRecord::Migration[8.1]
  def up
    create_table :member_notes do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.string :source, limit: 40, index: true
      t.string :kind, null: false
      t.text :body, null: false
      t.string :engine, null: false
      t.string :origin, null: false
      t.bigint :original_id, null: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps
      t.index [:member_id, :kind], unique: true
      t.index [:origin, :kind, :original_id], unique: true
      t.check_constraint "kind IN ('member_notepad','member_staff_note')", name: "member_note_audience"
    end
  end

  def down
    if select_value("SELECT 1 FROM member_notes LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Save private notepads and staff records before restoring an earlier database."
    end

    drop_table :member_notes
  end
end
