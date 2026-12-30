class Alert < ApplicationRecord
  belongs_to :member
  belongs_to :post

  scope :unread, -> { where(read_at: nil) }

  def self.visible_to(member)
    return none unless member&.login_allowed?

    where(member: member, post_id: Post.visible_to(member).select(:id))
  end

  def self.lock_mail_cursor!
    with_connection do |db|
      # On PostgreSQL, a lower ID can belong to a transaction that has yet to commit.
      db.execute("LOCK TABLE alerts IN SHARE MODE NOWAIT") if db.adapter_name == "PostgreSQL"
    end
  end

  # Use one row per reader and post. A direct mention wins over a subscription.
  def self.publish(post)
    handles = MentionHandles.from(post)
    subscribers = TopicFollow.where(kind: "subscription", topic_id: post.topic_id).select(:member_id)
    subscribers = subscribers.where.not(member_id: ForumMute.members_for(post.topic_id))
    recipients = Member.receiving_alert("reply").where(id: subscribers)
    if handles.any?
      mentioned = Member.receiving_alert("mention").where("LOWER(name) IN (?)", handles)
      recipients = recipients.or(mentioned)
    end
    recipients.where.not(id: post.member_id).unsuspended.find_in_batches do |members|
      rows = members.filter_map do |member|
        next unless member.login_allowed? && Post.visible_to(member).exists?(post.id)

        mentioned = handles.include?(member.name.downcase) && (!member.has_attribute?(:alert_on_mention) || member.alert_on_mention?)
        reason = mentioned ? "mention" : "reply"
        { member_id: member.id, post_id: post.id, reason: reason }
      end
      insert_all(rows, unique_by: %i[member_id post_id]) if rows.any?
    end
  end

  # This is called only by the new-topic publication path, after ordinary
  # mentions have been inserted. The unique post/reader index gives those
  # mentions priority over a forum watch without issuing a duplicate.
  def self.publish_new_topic(post)
    watchers = ForumWatch.where(forum_id: post.topic.forum_id).select(:member_id)
    muted = ForumMute.members_for(post.topic_id)
    Member.receiving_alert("new_topic").where(id: watchers).where.not(id: muted)
      .where.not(id: post.member_id).unsuspended.find_in_batches do |members|
      rows = members.filter_map do |member|
        next unless member.login_allowed? && Post.visible_to(member).exists?(post.id)

        { member_id: member.id, post_id: post.id, reason: "new_topic" }
      end
      insert_all(rows, unique_by: %i[member_id post_id]) if rows.any?
    end
  end
end
