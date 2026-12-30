class HistoricalPostEdit < ApplicationRecord
  belongs_to :post
  belongs_to :editor, class_name: "Member", optional: true
  encrypts :reason
  validates :edited_at, presence: true
  validates :edit_count, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 4_294_967_295 }
end
