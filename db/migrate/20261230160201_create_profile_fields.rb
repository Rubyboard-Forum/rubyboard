class CreateProfileFields < ActiveRecord::Migration[8.1]
  def change
    create_table :profile_fields do |t|
      t.string :name, null: false
      t.string :hint, null: false, default: ""
      t.string :audience, null: false, default: "members"
      t.boolean :in_posts, null: false, default: false
      t.integer :lock_version, null: false, default: 0
      t.index "LOWER(name)", unique: true, name: "unique_profile_field_name"
      t.index :in_posts, unique: true, where: "in_posts", name: "one_post_profile_field"
      t.check_constraint "audience IN ('members', 'public')", name: "valid_field_audience"
      t.timestamps
    end

    create_table :profile_values do |t|
      t.references :profile_field, null: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.text :body, null: false
      t.string :audience, null: false, default: "members"
      t.boolean :in_posts, null: false, default: false
      t.index [:member_id, :profile_field_id], unique: true
      t.check_constraint "audience IN ('private', 'members', 'public')", name: "valid_profile_audience"
      t.check_constraint "NOT in_posts OR audience != 'private'", name: "private_fields_off_posts"
      t.timestamps
    end
  end
end
