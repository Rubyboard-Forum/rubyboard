class AddMemberLifecycle < ActiveRecord::Migration[8.1]
  def change
    add_column :members, :password_recovery_digests, :json, null: false, default: []
    add_column :members, :closed_at, :datetime
  end
end
