class CreateImportReferences < ActiveRecord::Migration[8.1]
  def change
    create_table :import_references do |t|
      t.string :source, null: false
      t.string :kind, null: false
      t.integer :original_id, null: false
      t.integer :local_id, null: false
      t.string :original_name
      t.index %i[source kind original_id], unique: true
      t.index %i[kind local_id]
    end
  end
end
