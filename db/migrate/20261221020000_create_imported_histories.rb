class CreateImportedHistories < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_histories do |t|
      t.string :source, null: false
      t.string :origin, null: false
      t.string :engine, null: false
      t.string :kind, null: false
      t.string :original_table, null: false
      t.integer :original_id, null: false
      t.datetime :occurred_at
      t.datetime :expires_at
      t.text :payload, null: false
      t.references :actor, index: false, foreign_key: { to_table: :members, on_delete: :nullify }
      t.references :member, index: false, foreign_key: { on_delete: :nullify }
      t.references :forum, index: false, foreign_key: { on_delete: :nullify }
      t.references :topic, index: false, foreign_key: { on_delete: :nullify }
      t.references :post, index: false, foreign_key: { on_delete: :nullify }
      t.index [:source, :origin, :original_table, :original_id], unique: true, name: "history_identity"
      t.index [:source, :kind, :occurred_at, :id], name: "history_by_source"
      t.index [:post_id, :kind, :member_id]
      t.index :expires_at
    end
  end
end
