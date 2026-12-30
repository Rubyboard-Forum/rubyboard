class CreateLegacyAliases < ActiveRecord::Migration[8.1]
  def change
    create_table :legacy_aliases do |t|
      t.string :batch, null: false, index: true
      t.string :source, null: false
      t.string :kind, null: false
      t.integer :original_id, null: false
      t.integer :local_id, null: false
      t.index [:source, :kind, :original_id], unique: true
    end
  end
end
