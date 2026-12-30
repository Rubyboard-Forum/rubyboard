class KeepImportedDisplaySettings < ActiveRecord::Migration[8.1]
  def change
    add_column :archive_identities, :display_settings, :text
  end
end
