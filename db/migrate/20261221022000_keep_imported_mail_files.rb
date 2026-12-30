class KeepImportedMailFiles < ActiveRecord::Migration[8.1]
  def up
    create_table :imported_mail_files do |t|
      t.references :imported_message, null: false, foreign_key: { on_delete: :cascade }
      t.text :name, :sha256, :encoded_data, null: false
      t.text :comment
      t.integer :byte_size, null: false
      t.datetime :released_at
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
  end

  def down
    if select_value("SELECT 1 FROM imported_mail_files LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Restore the pre-import backup to avoid losing private files"
    end
    drop_table :imported_mail_files
  end
end
