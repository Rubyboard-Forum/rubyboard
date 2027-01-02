class CreateAccountMailAttempts < ActiveRecord::Migration[8.1]
  def change
    create_table :account_mail_attempts do |t|
      t.string :recipient_key, null: false, limit: 64
      t.string :source_key, null: false, limit: 64
      t.string :sender_key, limit: 64
      t.datetime :attempted_at, null: false
      t.index :attempted_at
    end
  end
end
