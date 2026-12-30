class MemberNote < ApplicationRecord
  belongs_to :member
  encrypts :body
  attr_readonly :member_id, :kind, :source, :origin, :original_id, :engine

  scope :pad_for, ->(member) { where(member: member, kind: BoardMove::MemberNotes::PAD) }

  def self.import!(row, member_id, source)
    raise BoardMove::Invalid, "Unknown private note owner" unless member_id
    create!(source: source, member_id: member_id, kind: row.fetch("kind"), body: row.dig("data", "text"),
      origin: row.fetch("origin"), engine: row.fetch("engine"), original_id: row.fetch("id"))
  rescue ActiveRecord::RecordNotUnique
    raise BoardMove::Invalid, "Duplicate private note"
  end

  def self.export(package)
    joins(:member).where(members: { closed_at: nil }).find_each(batch_size: 16) do |note|
      package.add_history(note.transfer, preserved: true)
    end
  end

  def self.blank_pad(member)
    new(member: member, kind: BoardMove::MemberNotes::PAD, origin: SecureRandom.hex(16),
      original_id: member.id, engine: "rubyboard")
  end

  def transfer
    BoardMove::MemberNotes.build(engine: engine, origin: origin, original_id: original_id,
      member: member_id, kind: kind, body: body)
  end

  def revision = persisted? ? "#{id}-#{lock_version}" : "new"

  validate do
    errors.add(:body, :invalid) unless BoardMove::MemberNotes.valid_text?(body)
  end
end
