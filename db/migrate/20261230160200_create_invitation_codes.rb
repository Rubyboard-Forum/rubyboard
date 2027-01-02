class CreateInvitationCodes < ActiveRecord::Migration[8.1]
  def change
    create_table :invitation_codes do |t|
      t.references :inviter, null: false, foreign_key: { to_table: :members, on_delete: :cascade }
      t.string :code_digest, null: false
      t.datetime :expires_at, null: false
      t.datetime :created_at, null: false
      t.index :code_digest, unique: true
      t.index :expires_at
    end
  end
end
