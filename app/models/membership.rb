class Membership < ApplicationRecord
  belongs_to :member
  belongs_to :group

  validates :member_id, uniqueness: { scope: :group_id }
  validate :active_member, on: :create
  after_save { ForumAccess.invalidate! }
  after_destroy { ForumAccess.invalidate! }
  after_rollback { ForumAccess.invalidate! }

  private

  def active_member
    errors.add(:member, "must have an active account") if member && !member.login_allowed?
  end
end
