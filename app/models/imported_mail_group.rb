# A historical address, never a delivery list. Group renames or removal
# must neither change a sent header nor grant its members mailbox access.
class ImportedMailGroup < ApplicationRecord
  belongs_to :imported_message
  belongs_to :group, optional: true
  encrypts :name

  def transfer
    row = { "name" => name, "blind" => blind? }
    group_id ? row.merge("id" => group_id) : row.merge("retired" => true)
  end
end
