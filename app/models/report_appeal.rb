class ReportAppeal < ApplicationRecord
  OUTCOMES = { "upheld" => "Uphold warning", "overturned" => "Withdraw warning" }.freeze

  belongs_to :report
  belongs_to :reviewer, class_name: "Member", optional: true
  encrypts :statement, :review_reason
  validates :statement, presence: true, length: { maximum: 2000 }
  validates :outcome, inclusion: { in: OUTCOMES.keys }, if: :reviewed_at?
  validates :review_reason, presence: true, length: { maximum: 1000 }, if: :reviewed_at?
  validates :reviewer, presence: true, if: :reviewed_at?

  def pending? = reviewed_at.nil?
  def decision = outcome == "overturned" ? "Warning withdrawn" : "Warning upheld"
end
