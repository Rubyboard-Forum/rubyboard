class CreateTopicPrefixes < ActiveRecord::Migration[8.1]
  def change
    create_table :topic_prefixes do |t|
      t.references :forum, null: false, foreign_key: { on_delete: :cascade }
      t.string :name, null: false, limit: 24
      t.string :tone, null: false, default: "blue"
      t.integer :position, null: false, default: 10
      t.boolean :staff_only, null: false, default: false
      t.boolean :retired, null: false, default: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    add_index :topic_prefixes, "forum_id, LOWER(name)", unique: true, name: "prefix_name_per_forum"
    create_table :topic_labels do |t|
      t.references :topic, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.references :topic_prefix, null: false, foreign_key: { on_delete: :cascade }
      t.timestamps
    end
  end
end
