class ModerationEvent < ApplicationRecord
  belongs_to :actor, class_name: "Member"
  belongs_to :forum
  belongs_to :related_forum, class_name: "Forum", optional: true
  encrypts :reason
  normalizes :reason, with: ->(text) { text.strip }
  validates :reason, presence: true, length: { maximum: 500 }
  validates :action, presence: true, length: { maximum: 50 }
  validates :target_type, inclusion: { in: %w[Post Topic] }
  validates :target_id, presence: true

  # Keep a stable identifier even after a merge or permanent author deletion.
  def self.record!(actor:, action:, target:, forum:, reason:, related_forum: nil)
    create!(actor: actor, action: action.to_s, target_type: target.class.name, target_id: target.id,
      forum: forum, related_forum: related_forum, reason: reason)
  end

  def self.visible_to(member)
    return none unless member&.login_allowed?
    ids = ForumAccess.for(member).ids_for(:moderate)
    where(forum_id: ids, related_forum_id: [nil, *ids])
  end

  def readonly? = persisted?
end
