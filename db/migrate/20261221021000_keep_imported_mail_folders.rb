class KeepImportedMailFolders < ActiveRecord::Migration[8.1]
  def change
    change_table :imported_recipients do |t|
      t.boolean :via_group, :replied, :forwarded, :forwarded_message, null: false, default: false
      t.boolean :inbox, null: false, default: true
    end

    create_table :imported_mail_groups do |t|
      t.references :imported_message, null: false, foreign_key: { on_delete: :cascade }
      t.references :group, foreign_key: { on_delete: :nullify }
      t.text :name, null: false
      t.boolean :blind, null: false
    end

    create_table :imported_mail_folders do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.text :name, null: false
    end

    create_table :imported_mail_filings do |t|
      t.references :imported_message, null: false, foreign_key: { on_delete: :cascade }
      t.references :imported_mail_folder, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.boolean :sent, null: false
      t.index [:imported_mail_folder_id, :sent, :imported_message_id], unique: true, name: "imported_mail_folder_contents"
    end
  end
end
