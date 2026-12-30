# These are unsent originals. An address never makes the recipient a reader
# and no message delivery callbacks run when a draft is saved or removed.
class ImportedMailDraft < ApplicationRecord
  belongs_to :member
  belongs_to :private_message, optional: true
  belongs_to :imported_message, optional: true
  encrypts :subject, :body, :addresses

  scope :available, ->(at = Time.current) { where("expires_at > ?", at) }
  scope :owned_by, ->(member, at: Time.current) { available(at).where(member: member) }

  def recipients
    JSON.parse(addresses, max_nesting: 2, allow_duplicate_key: false).slice("to", "bcc")
  end

  def named_recipients
    lists = recipients
    names = Member.where(id: lists.values.flatten).pluck(:id, :name).to_h
    lists.transform_values do |ids|
      ids.filter_map { |id| { id: id, name: names.fetch(id) } if names.key?(id) }
    end
  end

  def transfer(at: Time.current)
    row = { "id" => id, "member" => member_id, "subject" => subject, "body" => body, "time" => created_at.to_i,
      "imported_until" => expires_at.to_i }.merge(recipients)
    if private_message_id && self.class.direct_reply(member_id, private_message_id, at: at)
      row.merge!("reply_type" => "message", "reply" => private_message_id)
    elsif imported_message_id && self.class.envelope_reply(member_id, imported_message_id, at: at)
      row.merge!("reply_type" => "mail_item", "reply" => imported_message_id)
    end
    BoardMove::MailDraft.validate!(row)
  end

  def self.direct_reply(member_id, id, at: Time.current)
    PrivateMessage.available(at).where(recipient_id: member_id, recipient_removed_at: nil).exists?(id)
  end

  def self.envelope_reply(member_id, id, at: Time.current)
    ImportedRecipient.retained.where(member_id: member_id, imported_message_id: id).exists? &&
      ImportedMessage.available(at).exists?(id)
  end
end
