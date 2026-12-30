# An address in the old database is never proof of ownership. A board owner
# must verify control of the exact old account before issuing a private code.
class ArchiveIdentity < ApplicationRecord
  class Unavailable < StandardError; end

  belongs_to :member
  belongs_to :reviewer, class_name: "Member", optional: true
  encrypts :contact, :earlier_name, :signature, :display_settings, :stored_account_fields
  before_validation :index_standing
  scope :standing_review, -> { pending.where(standing_review_required: true) }

  def account_fields=(fields)
    self.stored_account_fields = fields.nil? ? nil : JSON.generate(BoardMove::AccountFields.validate!(fields))
  end

  def account_fields
    return unless has_attribute?(:stored_account_fields) && stored_account_fields
    BoardMove::AccountFields.parse(stored_account_fields)
  end

  def standing_hold
    BoardMove::AccountFields.hold(account_fields)
  end

  # The queue can use the index. Issuance and redemption always recheck
  # the encrypted source record, even if the cached flag is out of sync.
  def index_standing
    return unless has_attribute?(:standing_review_required)
    self.standing_review_required = !standing_hold.nil?
  end
  private :index_standing

  validates :status, inclusion: { in: %w[active restricted unknown guest] }
  scope :pending, -> { where(claimed_at: nil).where.not(status: "guest") }

  # Distinguish an intentional blank public field from a later deletion.
  # A changed profile never regains an older value on export or claim.
  def archived_signature_for(owner)
    return if owner.id != member_id || owner.closed? || status == "guest"
    visible = owner.signature.to_s
    hidden = has_attribute?(:signature_hidden) && signature_hidden?
    return unless hidden == visible.empty?
    signature if BoardMove::SignatureRecord.original?(signature, visible)
  end

  def reference
    ImportReference.find_by!(kind: "author", local_id: member_id)
  end

  def eligible?
    self.class.uncached { claim_holds.empty? }
  end

  def safe_groups?
    ClaimContext.load([self]).group_holds(member_id, reference).empty?
  end

  def self.claim_holds_for(records)
    context = ClaimContext.load(records.reject { |record| record.claimed_at? || record.status == "guest" })
    records.to_h { |record| [record.id, record.claim_holds(context: context)] }
  end

  # Use the same checks to explain a hold and to decide whether a claim can
  # proceed. Codes describe the account state without exposing contact data.
  def claim_holds(context: nil)
    return [:claimed] if claimed_at?
    return [:guest] if status == "guest"
    context ||= ClaimContext.load([self])

    holds = []
    holds << :source_restricted if status == "restricted"
    holds << :source_standing if standing_hold
    holds << :source_unknown unless %w[active restricted].include?(status)
    holds << :closed if member.closed?
    holds << :not_disabled unless member.suspended?
    holds << :local_owner if member.staff?
    holds << :existing_password if member.password_digest?
    holds << :existing_email if member.email? || member.verified?
    holds << :existing_email_less if member.email_less_status?
    holds << :dated_restriction if member.suspended_until?
    holds << :sanction_history if context.sanctioned.include?(member_id)
    holds << :forum_ban_history if context.forum_banned.include?(member_id)

    originals = context.originals.fetch(member_id, [])
    if originals.one? && originals.first.original_id.positive?
      holds.concat(context.group_holds(member_id, originals.first))
    elsif originals.size > 1
      holds << :ambiguous_reference
    else
      holds << :missing_reference
    end
    holds
  end

  def issue!(owner, password)
    with_lock do
      actor = Member.lock.find(owner.id)
      raise Unavailable unless actor.staff? && actor.login_allowed? && actor.matches_password?(password)
      member.lock!
      raise Unavailable unless eligible? && reference.original_id.positive?
      code = SecureRandom.urlsafe_base64(24)
      update!(reviewer: actor, reviewed_at: Time.current, reviewed_version: member.updated_at,
        claim_digest: Digest::SHA256.hexdigest(code), claim_expires_at: 30.minutes.from_now)
      code
    end
  end

  def cancel!
    with_lock do
      raise Unavailable if claimed_at
      update!(claim_digest: nil, claim_expires_at: nil)
    end
  end

  def self.claim!(code, password, confirmation)
    raise Unavailable unless /\A[a-zA-Z0-9_-]{32}\z/.match?(code) && password.present? && password == confirmation
    transaction do
      identity = pending.lock.find_by(claim_digest: Digest::SHA256.hexdigest(code))
      raise Unavailable unless identity && identity.claim_expires_at&.future?
      actor = identity.reviewer
      raise Unavailable unless actor&.staff? && actor.login_allowed?
      member = identity.member.lock!
      raise Unavailable unless identity.eligible? && identity.reviewed_version == member.updated_at
      reference = identity.reference
      raise Unavailable unless reference.original_id.positive?
      member.update!(password: password, password_confirmation: confirmation, suspended_at: nil,
        email_less_status: "active", show_online: false)
      reference.update!(kind: "claimed_author")
      identity.update!(contact: nil, earlier_name: nil, signature: identity.archived_signature_for(member), claimed_at: Time.current, claim_digest: nil, claim_expires_at: nil)
      member
    end
  end

  # One set of membership, reference and restriction lookups per queue page.
  # Claim issuance and redemption build a fresh context under their locks.
  ClaimContext = Data.define(:originals, :groups, :imported_groups, :granted_groups, :sanctioned, :forum_banned) do
    def self.load(records)
      ids = records.map(&:member_id)
      originals = ImportReference.where(kind: "author", local_id: ids).group_by(&:local_id)
      groups = Membership.where(member_id: ids).pluck(:member_id, :group_id).group_by(&:first).transform_values do |pairs|
        pairs.map(&:last)
      end
      group_ids = groups.values.flatten.uniq
      imported = ImportReference.where(kind: "group", source: originals.values.flatten.map(&:source).uniq, local_id: group_ids)
        .pluck(:source, :local_id).to_set
      grants = ForumGrant.where(group_id: group_ids).distinct.pluck(:group_id).to_set
      sanctioned = Sanction.where(member_id: ids).distinct.pluck(:member_id).to_set
      banned = ForumBan.where(member_id: ids).distinct.pluck(:member_id).to_set
      new(originals: originals, groups: groups, imported_groups: imported, granted_groups: grants,
        sanctioned: sanctioned, forum_banned: banned)
    end

    def group_holds(member_id, reference)
      group_ids = groups.fetch(member_id, [])
      holds = []
      holds << :outside_groups if group_ids.any? { |id| !imported_groups.include?([reference.source, id]) }
      holds << :group_grants if group_ids.any? { |id| granted_groups.include?(id) }
      holds
    end
  end
  private_constant :ClaimContext
end
