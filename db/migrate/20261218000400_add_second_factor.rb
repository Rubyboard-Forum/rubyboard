class AddSecondFactor < ActiveRecord::Migration[8.1]
  def change
    add_column :members, :otp_secret, :text
    add_column :members, :last_otp_at, :bigint
    add_column :members, :otp_recovery_digests, :json, default: [], null: false
  end
end
