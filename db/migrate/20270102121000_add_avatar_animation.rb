class AddAvatarAnimation < ActiveRecord::Migration[8.1]
  def up
    add_column :avatars, :animation_data, :binary
  end

  def down
    # SQLite's usual table rebuild can cascade to imported image originals.
    execute "ALTER TABLE avatars DROP COLUMN animation_data"
  end
end
