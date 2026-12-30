class HistoricalReportReopening < ApplicationRecord
  belongs_to :imported_history, optional: true
  belongs_to :report, optional: true
  belongs_to :reopened_by, class_name: "Member", optional: true
  validates :report_key, :record_key, format: { with: /\A[a-f0-9]{64}\z/ }
end
