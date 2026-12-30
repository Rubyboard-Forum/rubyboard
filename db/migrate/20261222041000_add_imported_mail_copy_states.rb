class AddImportedMailCopyStates < ActiveRecord::Migration[8.1]
  def change
    add_column :imported_messages, :sent_state, :text
    add_column :imported_recipients, :copy_state, :text
  end
end
