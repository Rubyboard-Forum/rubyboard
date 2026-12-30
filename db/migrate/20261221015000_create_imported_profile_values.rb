class CreateImportedProfileValues < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_profile_values do |t|
      t.references :member, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.string :engine, null: false
      t.string :field, null: false
      t.text :label, null: false
      t.text :value, null: false
      t.string :fingerprint, null: false
      t.boolean :personal, null: false, default: false
      t.index [:member_id, :engine, :field], unique: true
    end
  end
end
