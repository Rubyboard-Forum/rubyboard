# Inert evidence for an entire native catalog. Keep a separate encrypted
# copy per source, even when two boards share the same stock content.
module ImportedCatalogRecord
  extend ActiveSupport::Concern

  included do
    serialize :fields, coder: JSON
    encrypts :fields

    validates :source, format: { with: /\A[a-z0-9][a-z0-9_-]{0,39}\z/ }
    validate :valid_record
  end

  class_methods do
    def import!(row, source:)
      record_validator.validate!(row)
      create!(source: source, engine: row["engine"], catalog: row["catalog"],
        kind: row["kind"], origin_id: row["id"], fields: row["fields"])
    rescue ActiveRecord::RecordNotUnique
      raise BoardMove::Invalid, "Duplicate entry in a #{catalog_name} catalog"
    end

    # Export an identical catalog only once. Never join a partial catalog
    # to another source's records, even if the original IDs are disjoint.
    def verify_catalogs!(source: nil)
      duplicates = group(:catalog).having("COUNT(DISTINCT source) > 1")
      duplicates = duplicates.where(catalog: where(source: source).select(:catalog)) if source
      representatives = {}
      duplicates.pluck(:catalog).each_slice(100) do |catalogs|
        digests = {}
        records = where(catalog: catalogs)
        records.find_each(batch_size: 24, cursor: %i[catalog source kind origin_id]) do |entry|
          row = record_validator.validate!(entry.transfer_row)
          digest = digests[[entry.catalog, entry.source]] ||= Digest::SHA256.new
          digest.update(JSON.generate([row["engine"], row["kind"], row["id"], row["fields"].sort]))
        end
        expected = {}
        digests.each do |(catalog, owner), digest|
          representatives[catalog] ||= owner
          value = digest.digest
          expected[catalog] ||= value
          raise BoardMove::Invalid, "Conflicting #{catalog_name} catalogs" unless expected[catalog] == value
        end
      end
      representatives
    end

    def export(package)
      representatives = verify_catalogs!
      find_each(batch_size: 24) do |entry|
        next unless representatives.fetch(entry.catalog, entry.source) == entry.source
        row = record_validator.validate!(entry.transfer_row)
        package.add(row.fetch("type"), **row.except("type"))
      end
    end
  end

  def transfer_row
    { "type" => "#{self.class.catalog_name}_record", "engine" => engine, "catalog" => catalog, "kind" => kind,
      "id" => origin_id, "fields" => fields }
  end

  def readonly? = persisted?

  private

  def valid_record
    self.class.record_validator.validate!(transfer_row)
  rescue BoardMove::Invalid
    errors.add(:base, :invalid)
  end
end
