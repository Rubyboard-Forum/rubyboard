class MemberContact < ApplicationRecord
  belongs_to :member
  belongs_to :peer, class_name: "Member"

  validate :valid_contact

  # Direct imports may retain contacts between disabled archived accounts.
  # The interactive action checks both participants again under a transaction.
  def self.add!(actor, peer_id)
    transaction do
      member = Member.lock.find(actor.id)
      raise ForumWrite::Forbidden unless member.login_allowed?
      peer = Member.directory.lock.find(peer_id)
      raise ForumWrite::Forbidden if member == peer || !peer.login_allowed?
      find_or_create_by!(member: member, peer: peer)
    end
  end

  def self.remove!(actor, peer_id)
    transaction do
      member = Member.lock.find(actor.id)
      raise ForumWrite::Forbidden unless member.login_allowed?
      where(member: member, peer_id: peer_id).delete_all
    end
  end

  private

  def valid_contact
    if member_id == peer_id || member&.closed? || peer&.closed? ||
        ArchiveIdentity.where(member_id: [member_id, peer_id], status: "guest").exists?
      errors.add(:peer, :invalid)
    end
  end
end
