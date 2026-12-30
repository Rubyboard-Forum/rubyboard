class ConversationArchive < ApplicationRecord
  belongs_to :member
  belongs_to :peer, class_name: "Member"

  def self.reopen!(sender, recipient)
    where(member: sender, peer: recipient).or(where(member: recipient, peer: sender)).delete_all
  end
end
