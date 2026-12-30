class ForumBan < ApplicationRecord
  class Conflict < StandardError; end

  belongs_to :forum
  belongs_to :member
  belongs_to :moderation_event

  scope :active, -> { where(lifted_at: nil).where("expires_at IS NULL OR expires_at > ?", Time.current) }
  after_save { ForumAccess.invalidate! }
  after_rollback { ForumAccess.invalidate! }

  def self.revision(post)
    previous = find_by(member_id: post.member_id, forum_id: post.topic.forum_id)
    Digest::SHA256.hexdigest([post.id, post.member_id, post.topic_id, post.topic.forum_id,
      post.revision_number, previous&.moderation_event_id, previous&.lifted_at&.iso8601(6)].to_json)
  end

  def self.check_target!(access, post)
    raise ForumWrite::Forbidden if post.topic.board_pin? && !access.owner?
    raise ForumWrite::Forbidden unless access.can_moderate_member?(post.member, post.topic.forum)
  end

  def self.impose!(actor:, post:, revision:, duration:, confirm_name:, reason:)
    uncached do
      post.with_lock do
        raise ActiveRecord::RecordNotFound if post.removed?
        forum = post.topic.forum
        access = ForumWrite.check!(actor, forum.id, :moderate, changing_ban: true)
        check_target!(access, post)
        raise Conflict unless revision == self.revision(post)
        record = find_or_initialize_by(member: post.member, forum: forum)
        raise Conflict if record.persisted? && active.exists?(record.id)
        record.errors.add(:base, I18n.t("moderation_forms.choose_ban")) unless Sanction::DURATIONS.key?(duration)
        if duration == "ban" && confirm_name != post.member.name
          record.errors.add(:base, I18n.t("moderation_forms.confirm_forum_ban"))
        end
        raise ActiveRecord::RecordInvalid, record if record.errors.any?
        ending = Time.current + duration.to_i.minutes unless duration == "ban"
        record.assign_attributes(expires_at: ending, lifted_at: nil)
        record.log!(actor, post.id, reason, ending ? "until #{ending.utc.to_fs(:db)} UTC" : "permanent")
        record.save!
        record
      end
    end
  end

  def lift!(actor:, revision:, reason:)
    self.class.uncached do
      with_lock do
        access = ForumWrite.check!(actor, forum_id, :moderate, changing_ban: true)
        raise ForumWrite::Forbidden unless access.can_moderate_member?(member, forum)
        raise Conflict unless revision == moderation_event_id.to_s && self.class.active.exists?(id)
        log!(actor, moderation_event.target_id, reason, "lifted")
        update!(lifted_at: Time.current)
      end
    end
  end

  def log!(actor, post_id, reason, state)
    if reason.blank? || reason.size > 400
      errors.add(:base, I18n.t("moderation_forms.private_reason_length"))
      raise ActiveRecord::RecordInvalid, self
    end
    self.moderation_event = ModerationEvent.create!(actor: actor, forum: forum, target_type: "Post",
      target_id: post_id, action: state == "lifted" ? "lift_forum_ban" : "forum_ban",
      reason: "#{member.name} (#{state}) · #{reason}")
  end
end
