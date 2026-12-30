class PreservePostRendering < ActiveRecord::Migration[8.1]
  def change
    add_column :posts, :smileys_enabled, :boolean, null: false, default: true
    add_column :posts, :auto_links_enabled, :boolean, null: false, default: true
    add_column :posts, :render_source, :text
  end
end
