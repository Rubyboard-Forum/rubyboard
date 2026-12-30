class AddDeclaredToImportedMailFolders < ActiveRecord::Migration[8.1]
  def change
    add_column :imported_mail_folders, :declared, :boolean, null: false, default: false
  end
end
