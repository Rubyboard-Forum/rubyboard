class CreateMailThreadLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :mail_thread_links do |t|
      t.references :child_private_message, foreign_key: { to_table: :private_messages, on_delete: :cascade }, index: { unique: true }
      t.references :child_imported_message, foreign_key: { to_table: :imported_messages, on_delete: :cascade }, index: { unique: true }
      t.references :root_private_message, foreign_key: { to_table: :private_messages, on_delete: :cascade }
      t.references :root_imported_message, foreign_key: { to_table: :imported_messages, on_delete: :cascade }
      t.check_constraint "(child_private_message_id IS NULL) != (child_imported_message_id IS NULL)", name: "one_mail_thread_child"
      t.check_constraint "(root_private_message_id IS NULL) != (root_imported_message_id IS NULL)", name: "one_mail_thread_root"
      t.check_constraint "child_private_message_id IS NULL OR root_private_message_id IS NULL OR child_private_message_id <> root_private_message_id", name: "distinct_private_mail_thread"
      t.check_constraint "child_imported_message_id IS NULL OR root_imported_message_id IS NULL OR child_imported_message_id <> root_imported_message_id", name: "distinct_imported_mail_thread"
    end
  end
end
