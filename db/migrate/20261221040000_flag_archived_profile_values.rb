class FlagArchivedProfileValues < ActiveRecord::Migration[8.1]
  def change
    add_column :imported_profile_values, :archived, :boolean, null: false, default: false
  end
end
