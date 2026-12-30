class ForumWatch < ApplicationRecord
  belongs_to :member
  belongs_to :forum

  def self.forums_for(member)
    Forum.visible_to(member).where(id: where(member: member).select(:forum_id))
  end
end
