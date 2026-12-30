# An imported file belongs only to its original draft. Copying the text
# to the editor can never attach the file to a published post.
class DraftFile < ApplicationRecord
  include ImportedPrivateFile
  belongs_to :draft
  attr_readonly :draft_id
  scope :metadata, -> { select(:draft_id, *METADATA) }

  def self.hold!(draft:, **fields)
    raise Invalid, "Private file needs an original draft" unless draft.imported?
    store!({ draft: draft }, **fields)
  end
end
