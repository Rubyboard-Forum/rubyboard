class CreateImportedAccessRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_access_records do |t|
      t.string :source, null: false
      t.string :kind, null: false
      t.integer :position, null: false
      t.integer :local_group_id
      t.integer :local_member_id
      t.integer :local_forum_id
      t.text :payload, null: false
      t.timestamps
      t.index %i[source position], unique: true
      t.index %i[source kind]
    end
  end
end
