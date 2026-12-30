class CreateMemberContacts < ActiveRecord::Migration[8.1]
  def change
    create_table :member_contacts do |t|
      t.references :member, null: false, foreign_key: { to_table: :members, on_delete: :cascade }, index: false
      t.references :peer, null: false, foreign_key: { to_table: :members, on_delete: :cascade }
      t.datetime :created_at
      t.datetime :updated_at, null: false
      t.index %i[member_id peer_id], unique: true
      t.check_constraint "member_id <> peer_id", name: "member_contact_not_self"
    end
  end
end
