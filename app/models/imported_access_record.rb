# Source ACLs and restriction evidence are private review records. They are
# never evaluated by ForumAccess or copied into live moderation history.
class ImportedAccessRecord < ApplicationRecord
  encrypts :payload
  validates :kind, inclusion: { in: BoardMove::AccessRecord::KINDS }

  def fields = JSON.parse(payload)
end
