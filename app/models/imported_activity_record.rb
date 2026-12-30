class ImportedActivityRecord < ApplicationRecord
  # The native board's day key remains in the encrypted data. These rows
  # never increment counters or create registrations, topics or page views.
  include ImportedCatalogRecord

  def self.catalog_name = "activity"
  def self.record_validator = BoardMove::ActivityRecord
end
