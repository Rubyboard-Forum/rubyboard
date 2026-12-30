class AddAccounts < ActiveRecord::Migration[8.1]
  def change
    change_table :members do |t|
      t.string :email
      t.string :password_digest
      t.datetime :verified_at
      t.datetime :suspended_at
      t.string :role, null: false, default: "member"
      t.string :time_zone, null: false, default: "UTC"
      t.string :reset_nonce
      t.string :pending_challenge_digest
    end
    change_column_default :members, :avatar, from: nil, to: "fox"
    add_index :members, "LOWER(name)", unique: true, name: "unique_member_handle"
    add_index :members, "LOWER(email)", unique: true, name: "unique_member_email"

    create_table :sessions do |t|
      t.references :member, null: false, foreign_key: true
      t.string :token_digest, null: false, index: { unique: true }
      t.string :user_agent, null: false
      t.datetime :last_seen_at, null: false
      t.timestamps
    end
  end
end
