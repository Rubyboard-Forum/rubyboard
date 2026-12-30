class AddPublicIndexingToBoardSettings < ActiveRecord::Migration[8.1]
  def change
    add_column :board_settings, :public_indexing, :boolean, null: false, default: false
  end
end
