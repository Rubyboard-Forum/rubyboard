class ImportedInboxRecord < ApplicationRecord
  belongs_to :member
  belongs_to :peer, class_name: "Member", optional: true
  serialize :fields, coder: JSON
  encrypts :fields

  validates :source, format: { with: /\A[a-z0-9][a-z0-9_-]{0,39}\z/ }
  validate :valid_record

  scope :owned_by, ->(member) { where(member: member) }

  def self.import!(row, source:, member_id:, peer_id:)
    BoardMove::InboxRecord.validate!(row)
    create!(source: source, member_id: member_id, peer_id: peer_id, engine: row["engine"],
      catalog: row["catalog"], kind: row["kind"], origin_id: row["origin_id"], fields: row["fields"])
  rescue ActiveRecord::RecordNotUnique
    raise BoardMove::Invalid, "Duplicate entry in an inbox archive"
  end

  def self.export(package)
    find_each(batch_size: 16) do |entry|
      row = BoardMove::InboxRecord.validate!(entry.transfer_row)
      package.add("inbox_record", **row.except("type"))
    end
  end

  def engine_name = BoardMove::Guide::PROFILES.fetch(engine)
  def request? = kind == "buddy_request"

  def transfer_row
    row = { "type" => "inbox_record", "catalog" => catalog, "engine" => engine, "kind" => kind,
      "origin_id" => origin_id, "member" => member_id, "fields" => fields }
    row["peer"] = peer_id if peer_id
    row
  end

  private

  def valid_record
    BoardMove::InboxRecord.validate!(transfer_row)
  rescue BoardMove::Invalid
    errors.add(:base, :invalid)
  end
end
