module ConversationsHelper
  def unread_message_count
    @unread_message_count ||= if current_member
      archived = ConversationArchive.where(member: current_member).select(:peer_id)
      ignored = ConversationIgnore.peers_for(current_member)
      incoming = PrivateMessage.unread_for(current_member).where.not(sender_id: archived).where.not(sender_id: ignored).count
      incoming + ImportedMessage.mailbox(current_member, folder: "unread").count
    else
      0
    end
  end
end
