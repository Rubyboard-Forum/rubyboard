class ForumRule < ApplicationRecord
  class Conflict < StandardError; end

  PLACEMENTS = {
    "forum" => %i[forum], "compose" => %i[forum compose],
    "inline" => %i[forum topic compose], "page" => %i[forum compose], "link" => %i[forum topic compose]
  }.freeze

  belongs_to :forum, optional: true
  serialize :original, coder: JSON
  serialize :pending_presentation, coder: JSON
  serialize :prepared_presentation, coder: JSON
  serialize :published_presentation, coder: JSON
  encrypts :label, :original, :pending_presentation, :prepared_presentation, :published_presentation
  validates :source, allow_nil: true, format: { with: /\A[a-z0-9][a-z0-9_-]{0,39}\z/ }
  validate :valid_rule

  def self.import!(row, source:, forum_id:)
    BoardMove::ForumRuleRecord.validate!(row)
    unless (row.fetch("scope") == "discussion") == forum_id.present?
      raise BoardMove::Invalid, "Forum rules mapping does not match the source scope"
    end

    create!(forum_id: forum_id, source: source, scope: row.fetch("scope"), engine: row.fetch("engine"),
      origin_id: row.fetch("origin_id"), label: row.fetch("label"), original: row.fetch("original"),
      pending_presentation: row["presentation"], prepared_presentation: row["prepared"])
  end

  def self.for_new_rule(forum)
    new(forum: forum, scope: "discussion", engine: "rubyboard", origin_id: forum.id, label: forum.name, original: {})
  end

  # Pending imported content is preserved in the private transfer, but every
  # imported presentation still requires a new review before display.
  def transfer_row
    presentation = published_presentation || pending_presentation
    row = { "type" => "forum_rule", "scope" => scope, "forum" => forum_id || 0, "engine" => engine,
      "origin_id" => origin_id, "label" => label, "original" => original, "presentation" => presentation }
    if prepared_presentation && prepared_presentation != presentation
      row["prepared"] = prepared_presentation
    end
    row
  end

  def candidate = prepared_presentation || published_presentation || pending_presentation
  def public? = scope == "discussion" && published_presentation.present?
  def pending? = !public? && candidate.present?
  def editable? = scope == "discussion" && forum_id.present?

  def published_for(placement)
    return unless public? && PLACEMENTS.fetch(published_presentation.fetch("mode"), []).include?(placement)
    published_presentation
  end

  # Each action requires the version shown to the owner, so a different draft
  # or an intervening withdrawal cannot be silently published by a stale tab.
  def verify_version!(version)
    raise Conflict unless version == lock_version.to_s
  end

  def prepare!(presentation)
    raise Conflict unless editable?
    unless BoardMove::ForumRuleRecord.valid_presentation?(presentation)
      errors.add(:base, :invalid)
      raise ActiveRecord::RecordInvalid, self
    end
    existing = published_presentation || pending_presentation
    self.prepared_presentation = presentation == existing ? nil : presentation
    save!
  end

  def publish!(use_imported: false)
    raise Conflict unless editable? && candidate
    if use_imported
      raise Conflict unless pending_presentation && prepared_presentation && !public?
      update!(published_presentation: pending_presentation, pending_presentation: nil)
    else
      update!(published_presentation: candidate, pending_presentation: nil, prepared_presentation: nil)
    end
  end

  def withdraw!
    raise Conflict unless editable?
    existing = published_presentation || pending_presentation
    update!(published_presentation: nil, pending_presentation: nil,
      prepared_presentation: prepared_presentation == existing ? nil : prepared_presentation)
  end

  private

  def valid_rule
    unless (scope == "discussion") == forum_id.present?
      errors.add(:base, :invalid)
      return
    end
    BoardMove::ForumRuleRecord.validate!(transfer_row)
    if !editable? && published_presentation
      errors.add(:base, :invalid)
    end
    [pending_presentation, prepared_presentation, published_presentation].compact.each do |presentation|
      errors.add(:base, :invalid) unless BoardMove::ForumRuleRecord.valid_presentation?(presentation)
    end
  rescue BoardMove::Invalid
    errors.add(:base, :invalid)
  end
end
