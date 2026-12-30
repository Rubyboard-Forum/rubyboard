class ReportResolution < ApplicationRecord
  DISPOSITIONS = { "dismissed" => "Dismissed", "handled" => "Action taken", "warning" => "Issue a warning" }.freeze

  belongs_to :report
  belongs_to :resolver, class_name: "Member"
  encrypts :reason
  validates :disposition, inclusion: { in: DISPOSITIONS.keys }
  validates :reason, presence: true, length: { maximum: 1000 }

  def warning? = disposition == "warning"
end
