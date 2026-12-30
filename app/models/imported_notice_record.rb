class ImportedNoticeRecord < ApplicationRecord
  include ImportedCatalogRecord

  scope :notices, -> { where(kind: "notice") }

  def self.catalog_name = "notice"
  def self.record_validator = BoardMove::NoticeRecord

  def engine_name = BoardMove::Guide::PROFILES.fetch(engine)
  def form_status = { 1 => :enabled, 0 => :disabled, nil => :unknown }.fetch(fields["enabled"])
  def bytes = fields.fetch("bytes") { fields.fetch("text").bytesize }

  def preview
    text = fields.key?("parts") ? parts.find_by!(origin_id: 1).fields.fetch("text") : fields.fetch("text")
    text.truncate(800)
  end

  # Assemble the entire original in order and validate it before sending
  # anything. A missing part must never look like a shorter, valid notice.
  def write_text(file)
    sequence = BoardMove::NoticeRecord::Sequence.new
    sequence.accept(transfer_row)
    file.write(fields.fetch("text"))
    parts.find_each(batch_size: 4, cursor: %i[catalog source kind origin_id]) do |part|
      sequence.accept(part.transfer_row)
      file.write(part.fields.fetch("text"))
    end
    sequence.finish!
  end

  private

  def parts
    self.class.where(source: source, catalog: catalog, kind: "part")
  end
end
