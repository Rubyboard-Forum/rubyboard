class ChatLine < ApplicationRecord
  belongs_to :board_extension
  belongs_to :member
  validates :body, presence: true, length: { maximum: 400 }

  def self.for_reader(room, reader)
    scope = room.chat_lines.where(created_at: 24.hours.ago..)
    unless reader.staff?
      scope = scope.where.not(member_id: MessageBlock.where(member: reader).select(:blocked_id))
        .where.not(member_id: MessageBlock.where(blocked: reader).select(:member_id))
    end
    scope.order(id: :desc).limit(room.options.fetch("lines"))
  end

  def self.publish!(room, actor, body)
    room.with_lock do
      raise ActiveRecord::RecordNotFound unless room.active? && room.chat? && room.visible_to?(actor)
      sender = Member.lock.find(actor.id)
      raise ForumWrite::Forbidden unless sender.login_allowed?
      settings = BoardSetting.current
      PostingPolicy.check_links!(body, settings)
      if sender.needs_first_post_review?(settings)
        raise PostingPolicy::Blocked, I18n.t("spam_members.first_post_chat_required")
      end
      recent = where(member: sender, created_at: 1.minute.ago..)
      if recent.limit(12).count >= 12 || recent.exists?(body: body)
        raise PostingPolicy::Blocked, I18n.t("spam_members.repeated_chat")
      end
      SpamProtection.check_chat!(sender, body, recent)
      room.chat_lines.create!(member: sender, body: body)
      where("created_at <= ?", 24.hours.ago).delete_all
    end
  rescue SpamProtection::Blocked => error
    SpamActivity.record!("chat", error.signal)
    raise
  end
end
