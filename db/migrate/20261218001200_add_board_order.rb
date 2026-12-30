class AddBoardOrder < ActiveRecord::Migration[8.1]
  def change
    add_column :categories, :position, :integer
    add_column :forums, :position, :integer
  end
end
