# These choices are retained evidence, not live votes. They are disclosed only
# to the associated member in a visible topic or their personal download.
class HistoricalPollVote < ApplicationRecord
  belongs_to :poll
  belongs_to :member
  validates :choice, numericality: { only_integer: true, greater_than: 0 }
  validate :historical_choice

  private

  def historical_choice
    errors.add(:choice, "must identify a historical poll option") unless poll&.historical? && choice.to_i.between?(1, poll.options.length)
  end
end
