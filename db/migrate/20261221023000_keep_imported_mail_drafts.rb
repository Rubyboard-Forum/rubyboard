class KeepImportedMailDrafts < ActiveRecord::Migration[8.1]
  def up
    create_table :imported_mail_drafts do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.text :subject, :body, :addresses, null: false
      t.references :private_message, foreign_key: { on_delete: :nullify }
      t.references :imported_message, foreign_key: { on_delete: :nullify }
      t.datetime :expires_at, null: false, index: true
      t.timestamps
      t.check_constraint "private_message_id IS NULL OR imported_message_id IS NULL", name: "one_draft_reply"
    end
  end

  def down
    if select_value("SELECT 1 FROM imported_mail_drafts LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Restore the pre-import backup to avoid losing unsent drafts"
    end
    drop_table :imported_mail_drafts
  end
end
