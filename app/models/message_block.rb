class MessageBlock < ApplicationRecord
  belongs_to :member
  belongs_to :blocked, class_name: "Member"

  def self.between?(member, peer)
    where(member: member, blocked: peer).or(where(member: peer, blocked: member)).exists?
  end
end
