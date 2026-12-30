class SpamCleanupBatch < ApplicationRecord
  class Changed < StandardError; end

  belongs_to :actor, class_name: "Member"
  belongs_to :member
  belongs_to :undone_by, class_name: "Member", optional: true
  has_many :items, class_name: "SpamCleanupItem"

  # A receipt is only visible with moderation access to every original forum.
  # Individual actions remain visible separately through ModerationEvent.
  def self.visible_to(member, access: ForumAccess.for(member))
    ids = access.ids_for(:moderate)
    return none if ids.empty?

    outside = SpamCleanupItem.joins(:moderation_event).where.not(moderation_events: { forum_id: ids })
    where.not(id: outside.select(:spam_cleanup_batch_id))
  end

  def events
    items.map(&:moderation_event)
  end

  def undo!(actor, reason)
    self.class.uncached do
      self.class.transaction(requires_new: true) do
        receipt = self.class.visible_to(actor, access: ForumAccess.new(actor)).lock.find(id)
        raise Changed if receipt.undone_at?

        receipt.events.each do |event|
          post = Post.removed.find_by(id: event.target_id, removal_event_id: event.id)
          raise Changed unless post

          PostRemoval.change!(post, actor: actor, reason: reason,
            revision: PostRemoval.revision(post), restore: true)
        end
        receipt.update!(undone_by: actor, undone_at: Time.current)
      end
    end
  end
end
