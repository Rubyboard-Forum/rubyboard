class SavedPost < ApplicationRecord
  belongs_to :member
  belongs_to :post

  scope :available_to, ->(member) {
    where(member: member, post_id: Post.visible_to(member).select(:id))
  }
end
