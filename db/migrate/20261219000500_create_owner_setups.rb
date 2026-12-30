class CreateOwnerSetups < ActiveRecord::Migration[8.1]
  def change
    create_table :owner_setups do |t|
      t.string :token_digest, null: false
      t.datetime :expires_at, null: false
    end
  end
end
