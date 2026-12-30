class ImportedMailFile < ApplicationRecord
  include ImportedPrivateFile
  belongs_to :imported_message
  attr_readonly :imported_message_id
  scope :metadata, -> { select(:imported_message_id, *METADATA) }

  def self.hold!(message:, **fields)
    store!({ imported_message: message }, **fields)
  end
end
