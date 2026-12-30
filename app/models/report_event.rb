class ReportEvent < ApplicationRecord
  LABELS = { "reopened" => "Reopened historical report", "claim" => "Claimed", "release" => "Released", "note" => "Staff note",
    "resolve" => "Closed", "review" => "Reviewed appeal" }.freeze

  belongs_to :report
  belongs_to :actor, class_name: "Member"
  encrypts :staff_note
  validates :kind, inclusion: { in: LABELS.keys }
  validates :staff_note, presence: true, length: { maximum: 2000 }, if: -> { kind == "note" }
end
