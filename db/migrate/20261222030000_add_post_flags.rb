class AddPostFlags < ActiveRecord::Migration[8.1]
  def change
    add_column :posts, :edit_locked, :boolean, null: false, default: false
    add_column :posts, :counted, :boolean, null: false, default: true
    add_column :posts, :show_signature, :boolean, null: false, default: true
  end
end
