class AddMemberReadingControls < ActiveRecord::Migration[8.1]
  def change
    add_column :members, :show_images, :boolean, null: false, default: true
    add_column :members, :show_videos, :boolean, null: false, default: true
    add_column :members, :show_signatures, :boolean, null: false, default: true
    add_column :members, :show_avatars, :boolean, null: false, default: true
  end
end
