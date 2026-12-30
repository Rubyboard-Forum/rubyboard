class TrackRemovedMessageCopies < ActiveRecord::Migration[8.1]
  def change
    add_column :private_messages, :sender_removed_at, :datetime
    add_column :private_messages, :recipient_removed_at, :datetime
  end
end
