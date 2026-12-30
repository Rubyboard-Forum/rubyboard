# A receipt and a sent copy can belong to the same person. Always select
# the side explicitly, then recheck it under the member and message locks.
class MessageCopy
  attr_reader :side, :message

  def initialize(member, side, id)
    @member, @side, @id = member, side, id
    @message = find_message
  end

  def direct? = side == "direct"

  def remove!
    @member.with_lock do
      raise ForumWrite::Forbidden unless @member.login_allowed?
      @message = find_message(lock: true)
      direct? ? remove_direct : remove_imported
    end
  end

  private

  def find_message(lock: false)
    scope = case side
    when "direct" then PrivateMessage.retained_by(@member)
    when "sent", "received" then ImportedMessage.mailbox(@member, folder: side)
    else raise ActiveRecord::RecordNotFound
    end
    scope = scope.lock if lock
    scope.find(@id)
  end

  def remove_direct
    column = message.sender_id == @member.id ? :sender_removed_at : :recipient_removed_at
    message.update_columns(column => Time.current)
  end

  def remove_imported
    sent = side == "sent"
    # The original flags are read-only to ordinary edits. These conditional
    # updates permit exactly one transition, from retained to removed.
    changed = if sent
      ImportedMessage.where(id: message.id, sender: @member, sent_copy: true).update_all(sent_copy: false, sent_state: nil)
    else
      message.recipients.retained.where(member: @member).update_all(kept: false, opened: false, opened_at: nil, copy_state: nil)
    end
    raise ActiveRecord::RecordNotFound unless changed == 1
    folders = ImportedMailFolder.where(member: @member).select(:id)
    message.filings.where(imported_mail_folder_id: folders, sent: sent).delete_all
    # Files and labels belong to the letter. Reports hold their own evidence.
    message.destroy! unless message.reload.sent_copy? || message.recipients.retained.exists?
  end
end
