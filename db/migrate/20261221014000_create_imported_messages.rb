class CreateImportedMessages < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_messages do |t|
      t.references :sender, null: false, foreign_key: { to_table: :members }
      t.boolean :sent_copy, null: false
      t.text :subject
      t.text :body, null: false
      t.datetime :expires_at, null: false, index: true
      t.timestamps
      t.index [:sender_id, :sent_copy, :created_at]
    end

    create_table :imported_recipients do |t|
      t.references :imported_message, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, foreign_key: true
      t.boolean :blind, null: false
      t.boolean :kept, null: false
      t.boolean :opened, null: false
      t.index [:imported_message_id, :member_id], unique: true
      t.index [:member_id, :kept, :opened, :imported_message_id], name: "index_imported_mailbox"
    end

    # As with direct-message reports, the evidence snapshot has its own
    # expiry. Its source ID may refer to a copy already purged.
    change_column_null :message_reports, :private_message_id, true
    add_column :message_reports, :imported_recipient_id, :integer
    add_index :message_reports, :imported_recipient_id, unique: true
    add_check_constraint :message_reports, "(private_message_id IS NULL) != (imported_recipient_id IS NULL)",
      name: "one_reported_message_copy"
  end
end
