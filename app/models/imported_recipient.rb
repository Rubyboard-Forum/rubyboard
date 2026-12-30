class ImportedRecipient < ApplicationRecord
  belongs_to :imported_message
  belongs_to :member

  serialize :copy_state, coder: JSON
  encrypts :copy_state
  attr_readonly :imported_message_id, :member_id, :blind, :kept, :copy_state
  attr_readonly :via_group, :replied, :forwarded, :forwarded_message, :inbox
  scope :retained, -> { where(kept: true) }

  def transfer(labels)
    row = { "member" => member_id, "kept" => kept?, "blind" => blind?, "read" => kept? && opened? }
    return row unless kept?

    row["read_at"] = opened_at.to_i if opened? && opened_at
    row["state"] = copy_state if has_attribute?(:copy_state) && copy_state
    row["labels"] = labels if labels.any?
    row["inbox"] = false if !inbox? && labels.any?
    BoardMove::MailItem::COPY_FLAGS.each { |key| row[key] = true if self[key] }
    row
  end

  # An already-opened historical copy may have no recorded read time.
  # Only the first opening of an unread retained copy can fill that field.
  def mark_opened!(reader)
    return if opened?

    reader.with_lock do
      raise ForumWrite::Forbidden unless reader.login_allowed?
      at = Time.current.utc
      self.class.retained.where(id: id, member: reader, opened: false,
        imported_message_id: ImportedMessage.available(at).select(:id))
        .update_all(opened: true, opened_at: at)
    end
  end

  def self.received_by(member)
    return none unless member&.login_allowed?
    retained.where(member: member, imported_message_id: ImportedMessage.available.select(:id))
  end
end
