class CreateAvatars < ActiveRecord::Migration[8.1]
  def up
    add_column :members, :avatar_version, :string, limit: 24
    create_table :avatars do |t|
      t.references :member, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.binary :jpeg_data, null: false
      t.timestamps
    end
  end

  def down
    if connection.select_value("SELECT 1 FROM avatars LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Remove uploaded avatars before rolling back."
    end

    drop_table :avatars
    # Rebuilding members on SQLite can cascade into unrelated board data.
    execute "ALTER TABLE members DROP COLUMN avatar_version"
  end
end
