class ImportedSmileyRecord < ApplicationRecord
  # The source filenames, codes and settings are inert archival evidence.
  # None of these definitions participates in the live artwork renderer.
  include ImportedCatalogRecord

  def self.catalog_name = "smiley"
  def self.record_validator = BoardMove::SmileyRecord

  def self.export(package)
    representatives = verify_catalogs!
    current = nil
    sequence = nil
    find_each(batch_size: 24, cursor: %i[catalog source kind origin_id]) do |entry|
      next unless representatives.fetch(entry.catalog, entry.source) == entry.source
      if current != entry.catalog
        sequence&.finish!
        sequence = record_validator::Sequence.new
        current = entry.catalog
      end
      row = entry.transfer_row
      sequence.accept(row)
      package.add(row.fetch("type"), **row.except("type"))
    end
    sequence&.finish!
  end
end
