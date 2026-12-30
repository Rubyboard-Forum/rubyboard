class AddOpenedAtToImportedRecipients < ActiveRecord::Migration[8.1]
  def change
    add_column :imported_recipients, :opened_at, :datetime
    add_check_constraint :imported_recipients, "opened_at IS NULL OR (kept AND opened)", name: "imported_recipient_opened_at"
  end
end
