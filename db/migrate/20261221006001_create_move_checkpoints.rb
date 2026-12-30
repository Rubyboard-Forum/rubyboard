class CreateMoveCheckpoints < ActiveRecord::Migration[8.1]
  def change
    create_table :move_checkpoints do |t|
      t.string :source, null: false, index: { unique: true }
      t.string :approval, null: false
      t.integer :processed, default: 0, null: false
      t.integer :renamed, default: 0, null: false
      t.references :category, null: false, foreign_key: true
      t.references :forum, foreign_key: true
      t.references :topic, foreign_key: true
      t.timestamps
    end
  end
end
