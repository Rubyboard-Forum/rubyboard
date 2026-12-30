class PollVote < ApplicationRecord
  belongs_to :poll
  belongs_to :member

  validates :choice, numericality: { only_integer: true, greater_than: 0 }
  validate :listed_choice

  private

  def listed_choice
    errors.add(:poll, "is historical and closed") if poll&.historical?
    errors.add(:choice, "is not listed") if poll && choice.to_i > poll.options.size
  end
end
