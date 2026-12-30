class CreateForumRules < ActiveRecord::Migration[8.1]
  def change
    create_table :forum_rules do |t|
      t.references :forum, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.string :source
      t.string :scope, null: false
      t.string :engine, null: false
      t.integer :origin_id, null: false
      t.text :label, null: false
      t.text :original, null: false
      t.text :pending_presentation
      t.text :prepared_presentation
      t.text :published_presentation
      t.integer :lock_version, null: false, default: 0
      t.timestamps
      t.index %i[source engine scope origin_id], name: "index_forum_rules_on_original_identity"
      t.check_constraint "(scope = 'discussion' AND forum_id IS NOT NULL) OR (scope != 'discussion' AND forum_id IS NULL)", name: "forum_rules_valid_scope"
    end
  end
end
