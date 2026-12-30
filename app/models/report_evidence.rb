class ReportEvidence < ApplicationRecord
  RETENTION = 90.days
  belongs_to :report
  encrypts :body, :title

  scope :available, -> { where("expires_at > ?", Time.current) }
  def self.purge_expired!
    where("expires_at <= ?", Time.current).in_batches.delete_all
  end
end
