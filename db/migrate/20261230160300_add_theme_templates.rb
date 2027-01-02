class AddThemeTemplates < ActiveRecord::Migration[8.1]
  def up
    # Rebuilding board_extensions on SQLite cascades into theme images and chat lines.
    type = connection.adapter_name == "PostgreSQL" ? "BIGINT" : "INTEGER"
    execute "ALTER TABLE board_extensions ADD COLUMN template_parent_id #{type} REFERENCES board_extensions(id)"
    add_index :board_extensions, :template_parent_id
    add_column :board_extensions, :template_overrides, :json, null: false, default: {}

    create_table :theme_template_versions do |t|
      t.references :board_extension, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :part, null: false, limit: 25
      t.text :source, null: false
      t.datetime :created_at, null: false
      t.index [:board_extension_id, :part, :id]
    end
  end

  def down
    if select_value("SELECT 1 FROM theme_template_versions LIMIT 1") ||
        select_value("SELECT 1 FROM board_extensions WHERE template_parent_id IS NOT NULL OR CAST(template_overrides AS TEXT) <> '{}' LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Restore a backup from before editing templates."
    end

    if connection.adapter_name == "SQLite"
      ddl = select_value("SELECT sql FROM sqlite_schema WHERE type='table' AND name='board_extensions'")
      unless ddl.match?(/template_parent_id INTEGER REFERENCES board_extensions\(id\)/i)
        raise ActiveRecord::IrreversibleMigration, "Restore the earlier backup to roll back this schema."
      end
    end
    drop_table :theme_template_versions
    remove_index :board_extensions, :template_parent_id
    execute "ALTER TABLE board_extensions DROP COLUMN template_parent_id"
    execute "ALTER TABLE board_extensions DROP COLUMN template_overrides"
  end
end
