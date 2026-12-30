class AddForumAccess < ActiveRecord::Migration[8.1]
  def change
    add_column :forums, :access_mode, :string, null: false, default: "inherit"
    add_check_constraint :forums, "access_mode IN ('inherit', 'public', 'members', 'groups', 'staff')",
      name: "valid_forum_access_mode"

    create_table :groups do |t|
      t.string :name, null: false
      t.string :color, null: false, default: "#315d96"
      t.string :badge, null: false, default: ""
      t.timestamps
      t.index "LOWER(name)", unique: true, name: "unique_group_name"
    end

    create_table :memberships do |t|
      t.references :group, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, foreign_key: { on_delete: :cascade }
      t.timestamps
      t.index [:group_id, :member_id], unique: true
    end

    create_table :forum_grants do |t|
      t.references :forum, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :group, foreign_key: { on_delete: :cascade }
      t.string :audience, null: false
      %i[view read create_topic reply edit moderate].each do |action|
        t.boolean :"can_#{action}", null: false, default: false
      end
      t.timestamps
      t.index [:forum_id, :audience], unique: true, where: "group_id IS NULL", name: "unique_general_grant"
      t.index [:forum_id, :group_id], unique: true, where: "group_id IS NOT NULL", name: "unique_group_grant"
      t.check_constraint "(audience = 'group' AND group_id IS NOT NULL) OR " \
        "(audience IN ('members', 'guests') AND group_id IS NULL)", name: "valid_grant_audience"
      t.check_constraint "NOT can_read OR can_view", name: "read_requires_view"
      t.check_constraint "NOT (can_create_topic OR can_reply OR can_edit OR can_moderate) OR " \
        "(can_read AND audience != 'guests')", name: "write_requires_member_read"
      t.check_constraint "NOT can_moderate OR audience = 'group'", name: "moderate_requires_group"
    end
  end
end
