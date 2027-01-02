class PrivateMessage < ApplicationRecord
  RETENTION = 180.days
  LENGTH_LIMIT = 4_000

  belongs_to :sender, class_name: "Member"
  belongs_to :recipient, class_name: "Member"
  serialize :source_details, coder: JSON
  encrypts :source_details
  attr_readonly :source_details
  encrypts :body, :subject

  validate :valid_legacy_subject, if: -> { has_attribute?(:subject) }

  validates :body, presence: true, length: { maximum: ->(record) { record.validation_context == :migration ? 100_000 : LENGTH_LIMIT } }
  validates :submission_key, format: { with: /\A[0-9a-f]{32}\z/, message: ->(*) { I18n.t("private_account_flow.validation.submission_key") } }
  scope :available, ->(now = Time.current.utc) {
    where(imported_until: nil).where("created_at > ?", now - RETENTION).or(where("imported_until > ?", now))
  }
  scope :received_by, ->(member) { member&.login_allowed? ? available.where(recipient: member, recipient_removed_at: nil) : none }
  scope :unread_for, ->(member) { received_by(member).where(read_at: nil) }

  def self.between(member, peer)
    return none unless member&.login_allowed?
    retained_by(member).where(sender: peer, recipient: member).or(retained_by(member).where(sender: member, recipient: peer))
  end

  # Also used for the operator-assisted personal download of a verified account.
  def self.retained_by(member, at: Time.current.utc)
    messages = available(at)
    messages.where(sender: member, sender_removed_at: nil).or(messages.where(recipient: member, recipient_removed_at: nil))
  end

  # First contact per peer, for the newcomer quota only. Direct deliveries
  # still count after removal so deleting a sent copy cannot free a slot.
  # Imported letters count only where this member retains an actual delivery
  # from that sender. Neither a header nor a fellow recipient is a contact.
  def self.delivery_history(member, peer_ids, at: Time.current.utc)
    incoming = ImportedMessage.available(at).joins(:recipients)
      .merge(ImportedRecipient.retained.where(member: member))
      .where(sender_id: peer_ids).group(:sender_id).minimum(:created_at)
    direct = available(at)
    peer_ids.each_with_object({}) do |id, history|
      first = direct.where(sender: member, recipient_id: id).or(direct.where(sender_id: id, recipient: member))
        .order(:created_at, :id).pick(:sender_id, :created_at)
      if incoming[id] && (!first || incoming[id] <= first.last)
        history[id] = [id, incoming[id]]
      elsif first
        history[id] = first
      end
    end
  end

  # Use the peer's ID as the thread key. Neither endpoint accepts a second
  # participant from the browser, even for an administrator.
  def self.latest_for(member, name: nil, unread: false, archived: false)
    return none unless member&.login_allowed?
    peer = sanitize_sql_array(["CASE WHEN sender_id = ? THEN recipient_id ELSE sender_id END", member.id])
    messages = retained_by(member)
    archived_peers = ConversationArchive.where(member: member).select(:peer_id)
    messages = archived ? messages.where("#{peer} IN (?)", archived_peers) : messages.where("#{peer} NOT IN (?)", archived_peers)
    # Filter pairs before picking their latest message. The most recent
    # message might be outgoing even when the thread has an unread reply.
    if name.present? || unread
      peers = Member.where.not(id: member.id)
      peers = peers.with_name_containing(name) if name.present?
      peers = peers.where(id: unread_for(member).select(:sender_id)).where.not(id: ConversationIgnore.peers_for(member)) if unread
      messages = messages.where(sender: peers).or(messages.where(recipient: peers))
    end
    last_ids = messages.group(peer).select("MAX(id)")
    where(id: last_ids).order(id: :desc)
  end

  def has_subject? = has_attribute?(:subject) && subject.present?

  def peer_for(member)
    return sender if recipient_id == member.id
    return recipient if sender_id == member.id
    raise ActiveRecord::RecordNotFound
  end

  def self.deliver!(actor, peer_id, body:, key:)
    uncached do
      transaction do
        sender = Member.lock.find(actor.id)
        raise ForumWrite::Forbidden unless sender.login_allowed?
        peer = Member.lock.find_by(id: peer_id)
        if !peer&.accepts_private_messages? || sender == peer || MessageBlock.between?(sender, peer)
          raise PostingPolicy::Blocked, I18n.t("ui.message_recipient_unavailable")
        end

        text = body.strip
        previous = find_by(sender: sender, submission_key: key)
        if previous
          unless previous.recipient_id == peer.id && !previous.sender_removed_at? && previous.body == text
            raise PostingPolicy::Blocked, I18n.t("spam_members.message_form_used")
          end
          next previous
        end

        settings = BoardSetting.current
        PostingPolicy.check_links!(text, settings)
        if sender.needs_first_post_review?(settings)
          raise PostingPolicy::Blocked, I18n.t("spam_members.first_post_message_required")
        end
        recent = where(sender: sender, created_at: 24.hours.ago..)
        if recent.where(created_at: 1.minute.ago..).limit(5).count >= 5 || recent.limit(60).count >= 60
          raise PostingPolicy::Blocked, I18n.t("spam_members.message_rate")
        end
        SpamProtection.check_message!(sender, peer, text, recent)
        if !recent.exists?(recipient: peer) && recent.distinct.count(:recipient_id) >= 10
          raise PostingPolicy::Blocked, I18n.t("spam_members.message_recipient_rate")
        end
        message = create!(sender: sender, recipient: peer, body: text, submission_key: key)
        ConversationArchive.reopen!(sender, peer)
        message
      end
    end
  rescue SpamProtection::Blocked => error
    SpamActivity.record!("message", error.signal)
    raise
  end

  def self.purge_expired!
    now = Time.current.utc
    where(imported_until: nil).where("created_at <= ?", now - RETENTION).or(where("imported_until <= ?", now)).in_batches.delete_all
    ImportedMessage.purge_expired!(now)
    Draft.originals.where("expires_at <= ?", now).in_batches.delete_all
    DraftPhoto.purge_expired!(now)
    ImportedMailDraft.where("expires_at <= ?", now).in_batches.delete_all
    MessageReport.where("created_at <= ?", MessageReport::RETENTION.ago).in_batches.delete_all
  end

  private

  def valid_legacy_subject
    errors.add(:subject, I18n.t("private_account_flow.validation.subject", limit: MessageSubject::LIMIT)) unless MessageSubject.valid?(subject)
  end
end
