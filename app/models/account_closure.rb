class AccountClosure
  class Invalid < StandardError; end

  def self.close!(member, login:, password:, confirmation:)
    member.with_lock do
      raise ForumWrite::Forbidden unless member.login_allowed? && member.sessions.active.exists?(login.id)
      verify_target!(member, confirmation)
      raise Invalid, I18n.t("account_flow.password.current_invalid") unless member.matches_password?(password)
      close_record!(member)
    end
  end

  # An operator uses this on an offline restored copy to reapply a confirmed
  # closure recorded since the snapshot. Never infer identity from a name alone.
  def self.reapply!(member, confirmation:)
    member.with_lock do
      verify_target!(member, confirmation)
      close_record!(member)
    end
  end

  def self.verify_target!(member, confirmation)
    raise Invalid, I18n.t("account_flow.closure.owner") if member.staff?
    raise Invalid, I18n.t("account_flow.closure.already") if member.closed?
    raise Invalid, I18n.t("account_flow.closure.registered") unless member.password_digest?
    raise Invalid, I18n.t("account_flow.closure.confirmation") unless confirmation == member.name
  end

  def self.close_record!(member)
    # Keep one disabled attribution record. Posts, photos, revisions,
    # conversations and independently retained moderation evidence remain linked.
    member.update!(closed_at: Time.current, email: nil, verified_at: nil, email_less_status: nil,
      password_digest: nil, reset_nonce: nil, pending_challenge_digest: nil, otp_secret: nil,
      last_otp_at: nil, otp_recovery_digests: [], password_recovery_digests: [], rank_id: nil,
      signature: nil, avatar_version: nil, avatar: "fox", theme: "classic", locale: "en",
      time_zone: "UTC", show_online: false, **ReadingPreferences::MEDIA_FIELDS.index_with(true),
      alert_on_mention: false, alert_on_reply: false, alert_on_new_topic: false)
    member.memberships.delete_all
    ProfileValue.where(member: member).delete_all if ProfileValue.table_exists?
    PostThank.where(member: member).delete_all if PostThank.table_exists?
    # Keep the published media, but remove private upload details even on
    # withdrawn posts that might later be restored.
    PostImage.where(member: member).where.not(source_file: nil).update_all(source_file: nil)
    authored = Post.with_removed.where(member: member).select(:id)
    PostAttachment.where(post_id: authored).where.not(source_file: nil).update_all(source_file: nil)

    [Avatar, ImportedImageOriginal, MemberNote, Draft, ImportedMailDraft, ImportedProfileValue, SavedSearch, SavedPost, TopicFollow, ForumWatch, ForumMute, ReadMark, Alert, AlertMail, ChatLine,
      MessageBlock, MemberIgnore, ConversationArchive, ConversationIgnore].each do |model|
      model.where(member: member).delete_all
    end
    [MemberContact, ImportedInboxRecord].each do |model|
      model.where(member: member).or(model.where(peer: member)).delete_all
    end
    ImportedMailFolder.where(member: member).delete_all
    # Another participant can retain the letter, but an owner's historical
    # importance marks and action times are not shared correspondence.
    ImportedMessage.where(sender: member).update_all(sent_state: nil)
    ImportedRecipient.where(member: member).update_all(copy_state: nil)
    ImportedRankHolder.where(member: member).delete_all
    ArchiveIdentity.where(member: member).delete_all
    Invitation.where(inviter: member).delete_all
    InvitationCode.where(inviter: member).delete_all if InvitationCode.table_exists?
    ImportedHistory.where(member_id: member.id, kind: [BoardMove::MemberVisibility::KIND, BoardMove::WatchHistory::KIND, *BoardMove::AlertHistory::KINDS,
      BoardMove::SmfHistoryDetails::BOARD_READ, BoardMove::SmfHistoryDetails::SUBSCRIPTION]).delete_all
    ImportedHistory.where(member_id: member.id, kind: BoardMove::NativeTopicRatings::KIND).update_all(member_id: nil)
    ImportedHistory.pending_submissions.where(member_id: member.id).delete_all
    DraftPhoto.where(post_review_id: PostReview.pending.where(member: member).select(:id)).delete_all
    PostReview.pending.where(member: member).update_all(decision: "withdrawn", payload: nil,
      reason: nil, updated_at: Time.current)
    Report.where(assignee: member).update_all(assignee_id: nil)
  end
  private_class_method :verify_target!, :close_record!
end
