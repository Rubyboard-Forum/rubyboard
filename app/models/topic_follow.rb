class TopicFollow < ApplicationRecord
  belongs_to :member
  belongs_to :topic
  validates :kind, inclusion: { in: %w[subscription bookmark] }

  def self.topics_for(member, kind)
    return Topic.none unless member&.login_allowed?

    Topic.visible_to(member).where(id: where(member: member, kind: kind).select(:topic_id))
  end
end
