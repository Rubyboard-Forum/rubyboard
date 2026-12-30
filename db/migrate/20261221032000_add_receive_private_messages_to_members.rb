class AddReceivePrivateMessagesToMembers < ActiveRecord::Migration[8.1]
  def change
    add_column :members, :receive_private_messages, :boolean, null: false, default: true
    # Earlier import packages did not record who was allowed to write.
    # Let readers with a migrated identity choose after signing in.
    reversible do |direction|
      direction.up do
        execute "UPDATE members SET receive_private_messages = FALSE WHERE id IN (SELECT member_id FROM archive_identities)"
      end
    end
  end
end
