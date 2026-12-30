class ForumMute < ApplicationRecord
  belongs_to :member
  belongs_to :forum

  def self.excluding_muted(topics, member)
    topics.where.not(forum_id: where(member: member).select(:forum_id))
  end

  def self.members_for(topic_id)
    where(forum_id: Topic.where(id: topic_id).select(:forum_id)).select(:member_id)
  end
end
