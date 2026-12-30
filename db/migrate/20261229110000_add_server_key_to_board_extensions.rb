class AddServerKeyToBoardExtensions < ActiveRecord::Migration[8.1]
  def change
    # A null key always means data only, even when a slug matches a directory.
    add_column :board_extensions, :server_key, :string, limit: 40
    add_index :board_extensions, :server_key, unique: true
  end
end
