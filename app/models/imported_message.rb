# One encrypted body, with independent mailboxes. The original delivery
# flags can only narrow when an owner removes a copy. Opening a letter
# changes only that reader's state.
class ImportedMessage < ApplicationRecord
  belongs_to :sender, class_name: "Member"
  has_many :recipients, class_name: "ImportedRecipient", dependent: :delete_all
  has_many :address_groups, class_name: "ImportedMailGroup", dependent: :delete_all
  has_many :filings, class_name: "ImportedMailFiling", dependent: :delete_all
  has_many :mail_files, class_name: "ImportedMailFile", dependent: :delete_all
  serialize :sent_state, coder: JSON
  serialize :source_details, coder: JSON
  encrypts :source_details
  attr_readonly :source_details
  encrypts :body, :subject, :sent_state
  attr_readonly :sent_state
  attr_readonly :sender_id, :sent_copy, :expires_at, :subject, :body

  scope :available, ->(at = Time.current) { where("expires_at > ?", at) }
  scope :recent, -> { order(created_at: :desc, id: :desc) }

  def self.mailbox(member, folder: "all")
    return none unless member&.login_allowed?
    sent = available.where(sender: member, sent_copy: true)
    received = ImportedRecipient.retained.where(member: member)
    case folder
    when "sent" then sent
    when "inbox" then available.where(id: received.where(inbox: true).select(:imported_message_id))
    when "received" then available.where(id: received.select(:imported_message_id))
    when "unread"
      available.where(id: received.where(opened: false).select(:imported_message_id))
        .where.not(sender_id: ConversationIgnore.peers_for(member))
    when "all" then retained_by(member)
    else none
    end
  end

  # Used for the authenticated mailbox and for a verified operator export.
  def self.retained_by(member, at: Time.current)
    copies = ImportedRecipient.retained.where(member: member).select(:imported_message_id)
    where("expires_at > ?", at).merge(where(sender: member, sent_copy: true).or(where(id: copies)))
  end

  def sent_by?(member)
    sent_copy? && sender_id == member.id
  end

  def sent_state_for(member, at: Time.current)
    sent_state if member && sent_by?(member) && expires_at > at && has_attribute?(:sent_state)
  end

  def addresses_for(member) = Copies.new(member, [self]).addresses(self)
  def group_addresses_for(member) = Copies.new(member, [self]).groups(self)
  def labels_for(member) = Copies.new(member, [self]).labels(self)

  # The mailbox and the personal ZIP use the same visibility rules. Scope
  # each query to one reader before loading any labels or delivery flags.
  class Copies
    def initialize(member, messages)
      @member = member
      @ids = messages.map(&:id)
      @sent_ids = messages.filter_map { |message| message.id if member && message.sent_by?(member) }
    end

    def delivery(message)
      @received ||= ImportedRecipient.retained.where(member: @member, imported_message_id: @ids)
        .index_by(&:imported_message_id)
      @received[message.id]
    end

    def addresses(message)
      if @sent_ids.include?(message.id)
        @direct ||= ImportedRecipient.where(imported_message_id: @sent_ids, via_group: false)
          .joins(:member).order(:id).pluck(:imported_message_id, :member_id, "members.name", :blind).group_by(&:first)
        return @direct.fetch(message.id, []).map { |_, id, name, blind| { id: id, name: name, blind: blind } }
      end

      copy = delivery(message)
      return [] unless copy
      address = { id: @member.id, name: @member.name }
      [copy.via_group? ? address.merge(via_group: true) : address.merge(blind: copy.blind?)]
    end

    def groups(message)
      return [] unless @sent_ids.include?(message.id)
      @groups ||= ImportedMailGroup.where(imported_message_id: @sent_ids).order(:id)
        .pluck(:imported_message_id, :name, :blind).group_by(&:first)
      @groups.fetch(message.id, []).map { |_, name, blind| { name: name, blind: blind } }
    end

    def labels(message, at: Time.current)
      result = { sent: [], received: [] }
      return result unless @member && message.expires_at > at
      @filings ||= ImportedMailFiling.where(imported_message_id: @ids,
        imported_mail_folder_id: ImportedMailFolder.where(member: @member).select(:id))
        .preload(:imported_mail_folder).order(:id).group_by(&:imported_message_id)
      @filings.fetch(message.id, []).each do |filing|
        next unless filing.sent? ? @sent_ids.include?(message.id) : delivery(message)
        result[filing.sent? ? :sent : :received] << filing.imported_mail_folder.name
      end
      result
    end
  end

  def self.purge_expired!(now)
    count = where("expires_at <= ?", now).in_batches.delete_all
    ImportedMailFolder.prune_empty!
    count
  end
end
