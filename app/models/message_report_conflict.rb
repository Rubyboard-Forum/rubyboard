# A co-recipient must not review a group-mail complaint, even when the
# original message expires before its independently retained report.
class MessageReportConflict < ApplicationRecord
  belongs_to :message_report
  belongs_to :member
end
