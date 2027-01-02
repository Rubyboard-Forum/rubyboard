class CreateAddonLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :addon_links do |t|
      t.references :board_extension, null: false, foreign_key: { on_delete: :cascade }
      t.references :forum, null: false, foreign_key: { on_delete: :cascade }
      t.references :topic, foreign_key: { on_delete: :cascade }
      t.references :post, foreign_key: { on_delete: :cascade }
      t.string :name, null: false, limit: 40
      t.timestamps
    end
    add_index :addon_links, [:board_extension_id, :forum_id, :name], unique: true,
      where: "topic_id IS NULL", name: "addon_forum_keys"
    add_index :addon_links, [:board_extension_id, :topic_id, :name], unique: true,
      where: "topic_id IS NOT NULL", name: "addon_topic_keys"
    add_check_constraint :addon_links, "post_id IS NULL OR topic_id IS NOT NULL", name: "addon_post_needs_topic"
  end
end
