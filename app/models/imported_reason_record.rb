class ImportedReasonRecord < ApplicationRecord
  include ImportedCatalogRecord

  scope :definitions, -> { where(kind: "reason") }

  MYBB_LABELS = {
    "<lang:report_reason_rules>" => "Breaks Forum Rules",
    "<lang:report_reason_bad>" => "Inappropriate Content",
    "<lang:report_reason_spam>" => "Spam Content",
    "<lang:report_reason_wrong>" => "Wrong Forum",
    "<lang:report_reason_other>" => "Other"
  }.freeze
  PHPBB_LABELS = { "WAREZ" => "Warez", "SPAM" => "Spam", "OFF_TOPIC" => "Off-topic", "OTHER" => "Other" }.freeze

  def self.catalog_name = "reason"
  def self.record_validator = BoardMove::ReasonRecord

  def engine_name = BoardMove::Guide::PROFILES.fetch(engine, "RubyBoard")

  def original_label
    fields.fetch({ "mybb18" => "title", "rubyboard" => "label" }.fetch(engine, "reason_title"))
  end

  # Treat source language keys as text. Never resolve a source expression
  # or load a language file from the old installation.
  def suggested_label
    labels = case engine
    when "mybb18" then MYBB_LABELS
    when "rubyboard" then {}
    else PHPBB_LABELS
    end
    key = engine.start_with?("phpbb") ? original_label.upcase : original_label
    label = labels.fetch(key, original_label)
    label.strip if label.strip.length.between?(1, 100) && !label.match?(/[<>\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)
  end

  def applies_to = fields["appliesto"]

  def post_option?
    return false unless kind == "reason"
    return true unless engine == "mybb18"
    return true if applies_to == "all"
    # MyBB separates its target names with commas and never trims them.
    # A plugin may have introduced targets with different meanings.
    targets = applies_to.split(",", -1)
    targets.include?("post") && (targets - %w[post profile reputation]).empty?
  end

  def requires_details?
    case engine
    when "mybb18" then fields.fetch("extra") != 0
    when "rubyboard" then fields.fetch("require_details") == 1
    else original_label.casecmp?("OTHER")
    end
  end

  def position = fields.fetch({ "mybb18" => "disporder", "rubyboard" => "position" }.fetch(engine, "reason_order"))
  def long_description? = fields.key?("description_parts") || fields["reason_description"].to_s.length > 800

  def original_description
    return unless fields.key?("reason_description")
    first = fields.key?("description_parts") ? description_chunks.order(:origin_id).first!.fields.fetch("text") : fields.fetch("reason_description")
    first.length > 800 ? first.first(800) + "…" : first
  end

  def write_description(file)
    raise ActiveRecord::RecordNotFound unless fields.key?("reason_description")
    if fields.key?("description_parts")
      sequence = BoardMove::ReasonRecord::Sequence.new
      sequence.accept(transfer_row)
      description_chunks.find_each(cursor: %i[catalog source kind origin_id], batch_size: 4) do |part|
        sequence.accept(part.transfer_row)
        file.write(part.fields.fetch("text"))
      end
      sequence.finish!
    else
      file.write(fields.fetch("reason_description"))
    end
  end

  private

  def description_chunks
    first = origin_id * BoardMove::ReasonRecord::PART_FACTOR + 1
    self.class.where(source: source, catalog: catalog, engine: engine, kind: "description",
      origin_id: first...(first + fields.fetch("description_parts")))
  end
end
