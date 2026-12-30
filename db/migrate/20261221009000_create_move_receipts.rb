class CreateMoveReceipts < ActiveRecord::Migration[8.1]
  def change
    create_table :move_receipts do |t|
      t.string :source, null: false, index: { unique: true }
      t.string :engine, null: false
      t.string :checksum, null: false
      t.json :table_counts, null: false
      t.json :packaged, null: false
      t.integer :renamed, null: false
      t.integer :exceptions, null: false
      t.timestamps
    end
  end
end
