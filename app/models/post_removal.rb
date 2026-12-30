class PostRemoval
  class Conflict < StandardError; end

  # A confirmation only applies to the version and destination reviewed.
  def self.revision(post)
    subject = post.subject if post.has_attribute?(:subject)
    Digest::SHA256.hexdigest([post.id, post.topic_id, post.topic.forum_id, post.revision_number,
      post.removal_event_id, post.updated_at.iso8601(6), subject, post.edit_locked?].to_json)
  end

  def self.change!(post, actor:, reason:, revision:, restore:)
    Topic.transaction do
      topic = Topic.lock.find(post.topic_id)
      current = Post.with_removed.lock.where(topic_id: topic.id).find(post.id)
      current.topic = topic
      access = ForumWrite.check!(actor, topic.forum_id, :moderate)
      raise ForumWrite::Forbidden if topic.board_pin? && !access.owner?
      raise Conflict unless restore == current.removed? && revision == self.revision(current)
      raise ForumWrite::Forbidden if restore && current.removal_event.forum_id != topic.forum_id

      event = ModerationEvent.record!(actor: actor, target: current, forum: topic.forum,
        action: restore ? :restore_post : :hide_post, reason: reason)
      PostSearch::Index.ensure_ready!
      current.update!(removed_at: restore ? nil : event.created_at, removal_event: restore ? nil : event)
      topic.update_columns(updated_at: topic.posts.maximum(:created_at) || topic.created_at)
      current
    end
  end
end
