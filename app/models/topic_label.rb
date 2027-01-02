class TopicLabel < ApplicationRecord
  class Changed < StandardError; end

  belongs_to :topic
  belongs_to :topic_prefix
  validate :same_forum

  def self.for_topics(topics)
    return {} unless topics.any? && table_exists?

    joins(:topic, :topic_prefix).preload(:topic_prefix).where(topic_id: topics.map(&:id))
      .where("topic_prefixes.forum_id = topics.forum_id").to_h { |label| [label.topic_id, label.topic_prefix] }
  end

  def self.editable?(topic, member, access, current)
    return false unless member
    return access.owner? if topic.board_pin?
    return true if access.moderator?(topic.forum_id)
    return false if topic.locked? || current&.staff_only? || !access.allowed?(topic.forum_id, :edit)

    Post.with_removed.where(topic: topic).order(:id).pick(:member_id) == member.id
  end

  def self.change!(topic, actor, previous:, id:)
    topic.with_lock do
      access = ForumWrite.check!(actor, topic.forum_id, :read)
      label = lock.find_by(topic: topic)
      current = TopicPrefix.lock("FOR SHARE").find(label.topic_prefix_id) if label
      raise ForumWrite::Forbidden if BoardSetting.current.read_only? || !editable?(topic, actor, access, current)
      raise Changed unless previous == label&.id.to_s

      selected = TopicPrefix.choice!(topic.forum, id, access)
      next if current == selected
      label&.destroy!
      create!(topic: topic, topic_prefix: selected) if selected
      if access.moderator?(topic.forum_id)
        detail = "Prefix #{current&.name || '–'} → #{selected&.name || '–'}"
        ModerationEvent.record!(actor: actor, action: :change_topic, target: topic, forum: topic.forum, reason: detail)
      end
    end
  end

  private

  def same_forum
    errors.add(:topic_prefix, :invalid) unless topic && topic_prefix && topic.forum_id == topic_prefix.forum_id
  end
end
