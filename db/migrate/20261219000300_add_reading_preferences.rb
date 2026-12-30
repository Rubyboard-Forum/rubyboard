class AddReadingPreferences < ActiveRecord::Migration[8.1]
  def up
    add_column :members, :theme, :string, null: false, default: "classic"
    add_column :members, :locale, :string, null: false, default: "en"
    add_column :members, :show_online, :boolean, null: false, default: false
    add_index :sessions, :last_seen_at
  end

  def down
    remove_index :sessions, :last_seen_at
    # SQLite's usual table rebuild can cascade into members' posts.
    execute "ALTER TABLE members DROP COLUMN show_online"
    execute "ALTER TABLE members DROP COLUMN locale"
    execute "ALTER TABLE members DROP COLUMN theme"
  end
end
