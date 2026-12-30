# An owner can select individual public settings after inspecting the move.
# Keep the original values intact for a return to the source platform.
class ImportedSiteSetting < ApplicationRecord
  class Invalid < StandardError; end
  class Conflict < StandardError; end

  serialize :fields, coder: JSON, type: Hash
  encrypts :fields

  validates :source, format: { with: /\A[a-z0-9][a-z0-9_-]{0,39}\z/ }
  validates :engine, inclusion: { in: BoardMove::SiteSettingsRecord::ENGINES }
  validate :only_display_fields

  def self.import!(row, source:, issues:)
    values = BoardMove::SiteSettingsRecord.validate!(row)
    raise BoardMove::Invalid, "Duplicate board settings" if exists?(source: source)
    record = create!(source: source, engine: row.fetch("engine"), fields: values)
    if record.candidates.keys != record.proposals.keys
      issues << { "kind" => "site_settings", "id" => 0, "reason" => "Some original board settings need manual review" }
    end
    record
  end

  def readonly? = persisted?

  def candidates
    result = fields.except(*BoardMove::SiteSettingsRecord::CLOCK)
    if fields.key?("zone") || fields.key?("offset")
      result["time_zone"] = MemberClock.from_transfer(fields)
    end
    result
  end

  def proposals
    candidates.select do |key, value|
      next false if value.nil?
      board = BoardSetting.new(key => value)
      board.valid? && board[key] == value
    end
  end

  def apply!(keys:, revision:)
    unless keys.is_a?(Array) && keys.any? && keys.uniq.size == keys.size && keys.all?(String)
      raise Invalid
    end
    BoardSetting.transaction do
      board = BoardSetting.lock.find_or_initialize_by(id: 1)
      raise Conflict unless board.revision == revision
      selected = proposals.slice(*keys)
      raise Invalid unless selected.size == keys.size && selected.all? { |key, value| board[key] != value }
      board.update!(selected)
      board
    end
  rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
    raise Conflict
  end

  private

  def only_display_fields
    BoardMove::SiteSettingsRecord.validate_fields!(fields)
  rescue BoardMove::Invalid
    errors.add(:fields, :invalid)
  end
end
