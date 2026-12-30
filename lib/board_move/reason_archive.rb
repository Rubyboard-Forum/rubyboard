module BoardMove
  # Treat the new forum's configured choices as one more private snapshot.
  # Re-importing the same board must never enable a reason, create duplicates
  # or overwrite the administrator's changes.
  module ReasonArchive
    PLACEHOLDER = "0" * 32

    def self.export(package)
      ImportedReasonRecord.export(package)
      return unless ReportReason.exists?

      index = CatalogIndex.new(ProtectedReason)
      each_local { |record| index.add(record) }
      digest = index.hashes.fetch(PLACEHOLDER)
      catalog = digest.first(32)

      saved = ImportedReasonRecord.where(catalog: catalog)
      if (source = saved.pick(:source))
        prior = CatalogIndex.new(ProtectedReason)
        saved.where(source: source).find_each(batch_size: 24) { |row| prior.add(row.transfer_row) }
        raise Invalid, "Conflicting report reason catalog" unless prior.hashes.fetch(catalog) == digest
        return
      end

      each_local do |row|
        package.add("reason_record", **row.except("type").merge("catalog" => catalog))
      end
    end

    def self.each_local
      ReportReason.find_each do |reason|
        fields = { "label" => reason.label, "position" => reason.position, "enabled" => reason.enabled? ? 1 : 0,
          "require_details" => reason.require_details? ? 1 : 0 }
        yield({ "type" => "reason_record", "catalog" => PLACEHOLDER, "kind" => "reason", "engine" => "rubyboard",
          "id" => reason.id, "fields" => fields })
      end
    end
    private_class_method :each_local
  end
end
