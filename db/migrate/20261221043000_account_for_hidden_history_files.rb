class AccountForHiddenHistoryFiles < ActiveRecord::Migration[8.1]
  def change
    add_column :imported_histories, :pending_file, :boolean, null: false, default: false
    add_column :imported_histories, :byte_size, :integer
    add_index :imported_histories, :byte_size, where: "byte_size IS NOT NULL"
  end
end
