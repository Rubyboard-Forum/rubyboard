class ForumGrant < ApplicationRecord
  AUDIENCES = %w[guests members group].freeze

  belongs_to :forum
  belongs_to :group, optional: true

  validates :audience, inclusion: { in: AUDIENCES }
  validates :group, presence: true, if: -> { audience == "group" }
  validates :group_id, absence: true, unless: -> { audience == "group" }
  validates :group_id, uniqueness: { scope: [:forum_id, :audience] }
  validate :compatible_permissions
  after_save { ForumAccess.invalidate! }
  after_destroy { ForumAccess.invalidate! }
  after_rollback { ForumAccess.invalidate! }

  private

  def compatible_permissions
    errors.add(:base, :reading_requires_view) if can_read? && !can_view?
    return unless can_create_topic? || can_reply? || can_edit? || can_moderate?

    errors.add(:base, :posting_requires_read) unless can_read?
    errors.add(:base, :guests_view_read_only) if audience == "guests"
    errors.add(:base, :group_moderation_only) if can_moderate? && audience != "group"
  end
end
