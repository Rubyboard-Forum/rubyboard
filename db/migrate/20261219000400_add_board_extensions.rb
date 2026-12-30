class AddBoardExtensions < ActiveRecord::Migration[8.1]
  def up
    add_column :categories, :icon, :string, null: false, default: "auto"
    create_table :board_extensions do |t|
      t.string :slug, null: false
      t.string :kind, null: false
      t.json :manifest, null: false
      t.boolean :active, null: false, default: false
      t.timestamps
    end
    add_index :board_extensions, :slug, unique: true
    add_index :board_extensions, :kind, unique: true, where: "active = #{connection.quoted_true} AND kind = 'theme'"
    create_table :chat_lines do |t|
      t.references :board_extension, null: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, foreign_key: true
      t.text :body, null: false
      t.timestamps
    end
    add_index :chat_lines, [:board_extension_id, :created_at]
  end

  def down
    drop_table :chat_lines
    drop_table :board_extensions
    execute "ALTER TABLE categories DROP COLUMN icon"
  end
end
