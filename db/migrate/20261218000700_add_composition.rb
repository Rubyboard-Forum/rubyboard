class AddComposition < ActiveRecord::Migration[8.1]
  def change
    add_column :posts, :revision_number, :integer, null: false, default: 0

    create_table :post_revisions do |t|
      t.references :post, null: false, foreign_key: { on_delete: :cascade }
      t.text :body, null: false
      t.timestamps
    end

    create_table :drafts do |t|
      t.references :member, null: false, foreign_key: true
      t.references :destination, polymorphic: true, null: false
      t.string :subject, null: false, default: ""
      t.text :body, null: false, default: ""
      t.string :version, null: false
      t.string :submission_key, null: false
      t.timestamps
      t.index [:member_id, :destination_type, :destination_id], unique: true, name: "one_draft_per_destination"
    end

    create_table :submissions do |t|
      t.references :member, null: false, foreign_key: true
      t.string :submission_key, null: false
      t.references :destination, polymorphic: true, null: false
      t.integer :post_id
      t.timestamps
      t.index [:member_id, :submission_key], unique: true
    end
  end
end
