class CreateInvitations < ActiveRecord::Migration[8.1]
  def change
    create_table :invitations do |t|
      t.string :email, null: false
      t.string :token_digest, null: false, index: { unique: true }
      t.references :inviter, foreign_key: { to_table: :members }
      t.datetime :expires_at, null: false, index: true
      t.timestamps
    end

    # An open registration request must never replace a staff invitation.
    add_index :invitations, :email, unique: true, where: "inviter_id IS NULL", name: "signup_per_email"
    add_index :invitations, :email, unique: true, where: "inviter_id IS NOT NULL", name: "invite_per_email"
  end
end
