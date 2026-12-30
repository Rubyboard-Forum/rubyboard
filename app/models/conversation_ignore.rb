class ConversationIgnore < ApplicationRecord
  belongs_to :member
  belongs_to :peer, class_name: "Member"

  # Ignore is optional and applies only to conversations from ordinary
  # accounts. Messages from owners stay available as staff notices.
  def self.peers_for(member)
    where(member: member, peer_id: Member.where(role: "member").select(:id)).select(:peer_id)
  end
end
