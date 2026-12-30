# These are source records, not public attributes on a RubyBoard profile.
class ImportedProfileValue < ApplicationRecord
  belongs_to :member
  encrypts :value, :label
  scope :personal_for, ->(member) { where(member: member, personal: true, archived: false) }

  def self.import!(row, authors:, source_engine:)
    archived = row["type"] == "profile_archive"
    attrs = BoardMove::ProfileRecord.validate!(row, source_engine: archived ? "rubyboard" : source_engine)
    member_id = authors.fetch(attrs.fetch("member")) { raise BoardMove::Invalid, "Unknown profile account" }
    unless ArchiveIdentity.where.not(status: "guest").exists?(member_id: member_id)
      raise BoardMove::Invalid, "Missing or guest profile account"
    end
    attrs["personal"] = false if archived
    create!(attrs.except("member").merge("member_id" => member_id, "archived" => archived))
  end

  def self.export(package)
    find_each(batch_size: 50) do |record|
      fields = record.slice(:engine, :field, :label, :value, :fingerprint, :personal)
      fields["member"] = record.member_id
      fields["personal"] = false if record.archived?
      kind = record.archived? ? "profile_archive" : "profile"
      package.add(kind, **BoardMove::ProfileRecord.validate!(fields.merge("type" => kind)))
    end
  end
end
