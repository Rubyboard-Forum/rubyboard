class CreateSpamRules < ActiveRecord::Migration[8.1]
  def change
    create_table :spam_rules do |t|
      t.references :imported_history, null: false, foreign_key: true, index: { unique: true }
      t.string :kind, null: false
      t.text :literal, null: false
      t.text :folded, null: false
      t.boolean :enabled, default: false, null: false
      t.integer :lock_version, default: 0, null: false
      t.timestamps
      t.index [:kind, :folded], unique: true
      t.index [:kind, :enabled]
      t.check_constraint "kind IN ('name_rule', 'word_rule')", name: "local_spam_rule_kind"
    end

    create_table :spam_rule_edits do |t|
      t.references :spam_rule, null: false, foreign_key: true
      t.references :editor, foreign_key: { to_table: :members, on_delete: :nullify }
      t.text :literal, null: false
      t.boolean :enabled, null: false
      t.datetime :created_at, null: false
    end
  end
end
