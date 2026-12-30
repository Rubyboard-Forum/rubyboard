require "set"

module BoardMove
  # Never write an archive into the native application's active tables.
  # Recover older snapshots first and keep a changed source separately.
  class NativeCatalog
    attr_reader :approval_input
    PLACEHOLDER = "0" * 32

    def initialize(codec, issue:)
      @codec, @issue = codec, issue
    end

    def export(package, history:)
      hashes = history.catalog_hashes(@codec)
      if hashes.any?
        retained = unique_catalogs(hashes)
        history.each_catalog_row(@codec) do |row|
          package.add(@codec.type, **row.except("type")) if retained.include?(row["catalog"])
        end
      end
      return unless capture?

      index = CatalogIndex.new(@codec)
      source_rows.each { |row| index.add(row) }
      digest = index.hashes[PLACEHOLDER]
      unless digest
        report("Current #{@codec.label} tables are empty") if hashes.any?
        return
      end
      return if hashes.value?(digest)

      catalog = digest[0, 32]
      raise Invalid, "Conflicting #{@codec.label} catalog identity" if hashes.key?(catalog)
      report("Current #{@codec.label} differs from protected catalogs. Retained separately") if hashes.any?
      copied = CatalogIndex.new(@codec)
      source_rows(recheck: true).each do |row|
        copied.add(row)
        package.add(@codec.type, **row.merge("catalog" => catalog).except("type"))
      end
      raise Invalid, "#{@codec.label} changed during capture" unless copied.hashes[PLACEHOLDER] == digest
    end

    def apply(package, history:)
      @approval_input = nil
      return if package.respond_to?(:counts) && package.counts[@codec.type].to_i.zero?

      incoming = CatalogIndex.new(@codec)
      each_package_row(package) { |row| incoming.add(row) }
      hashes = incoming.hashes
      return if hashes.empty?
      raise Invalid, "Prepare protected history before retaining #{@codec.label}" unless history.prepared?

      existing = history.catalog_hashes(@codec)
      hashes.each do |catalog, digest|
        if existing.key?(catalog) && existing[catalog] != digest
          raise Invalid, "Conflicting #{@codec.label} catalog identity"
        end
      end
      restore = unique_catalogs(hashes, existing.values.to_set)
      each_package_row(package) do |row|
        history.save_catalog_row(@codec, row) if restore.include?(row["catalog"])
      end
      report("Duplicate #{@codec.label} catalogs already retained") if restore.size < hashes.size
      @approval_input = hashes.sort.map { |catalog, digest| [catalog, digest, restore.include?(catalog)] }
    end

    private

    def report(reason) = @issue.call(@codec.type, 0, reason)

    def unique_catalogs(hashes, known = Set.new)
      hashes.keys.sort.select { |catalog| known.add?(hashes.fetch(catalog)) }.to_set
    end

    def each_package_row(package)
      package.each do |row|
        yield row if row["type"] == @codec.type
      end
    end
  end
end
