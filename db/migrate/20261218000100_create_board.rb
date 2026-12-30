class CreateBoard < ActiveRecord::Migration[8.1]
  def change
    create_table :members do |t|
      t.string :name, null: false, index: { unique: true }
      t.string :avatar, null: false
      t.string :signature
      t.timestamps
    end

    create_table :categories do |t|
      t.string :name, null: false
    end

    create_table :forums do |t|
      t.references :category, null: false, foreign_key: true
      t.string :name, null: false
      t.string :description, null: false
    end

    create_table :topics do |t|
      t.references :forum, null: false, foreign_key: true
      t.string :title, null: false
      t.boolean :pinned, default: false, null: false
      t.boolean :locked, default: false, null: false
      t.timestamps
    end

    create_table :posts do |t|
      t.references :topic, null: false, foreign_key: true
      t.references :member, null: false, foreign_key: true
      t.text :body, null: false
      t.timestamps
      t.index [:topic_id, :id]
    end

    create_table :read_marks do |t|
      t.references :topic, null: false, foreign_key: true
      t.references :member, null: false, foreign_key: true
      t.integer :post_id, null: false
      t.index [:member_id, :topic_id], unique: true
    end
  end
end
