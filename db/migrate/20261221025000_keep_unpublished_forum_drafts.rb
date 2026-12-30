class KeepUnpublishedForumDrafts < ActiveRecord::Migration[8.1]
  DESTINATION = %i[member_id destination_type destination_id].freeze

  def up
    add_column :drafts, :imported, :boolean, null: false, default: false
    add_column :drafts, :expires_at, :datetime
    add_index :drafts, :expires_at
    remove_index :drafts, name: "one_draft_per_destination"
    add_index :drafts, DESTINATION, unique: true, where: "imported = #{connection.quoted_false}", name: "one_working_draft_per_destination"
    create_table :draft_files do |t|
      t.references :draft, null: false, foreign_key: { on_delete: :cascade }
      t.text :name, :sha256, :encoded_data, null: false
      t.text :comment
      t.integer :byte_size, null: false
      t.datetime :released_at
      t.integer :lock_version, null: false, default: 0
      t.string :review_generation
      t.timestamps
    end
  end

  def down
    if select_value("SELECT 1 FROM drafts WHERE imported = TRUE LIMIT 1") || select_value("SELECT 1 FROM draft_files LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Restore the pre-import backup to avoid losing original drafts and files"
    end
    drop_table :draft_files
    remove_index :drafts, name: "one_working_draft_per_destination"
    add_index :drafts, DESTINATION, unique: true, name: "one_draft_per_destination"
    remove_index :drafts, :expires_at
    remove_column :drafts, :expires_at
    remove_column :drafts, :imported
  end
end
