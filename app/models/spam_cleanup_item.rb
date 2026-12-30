class SpamCleanupItem < ApplicationRecord
  belongs_to :spam_cleanup_batch
  belongs_to :moderation_event
end
