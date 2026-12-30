require_relative "native_catalog"
require_relative "protected_smiley"

module BoardMove
  # The ready-to-display artwork transfer requires verified image bytes and
  # usable associations. This separate stock catalog preserves the exact
  # inert definitions, even when those associations or images are missing.
  # Inherited NativeCatalog#apply only writes authenticated archival rows.
  class NativeSmileyCatalog < NativeCatalog
    BATCH = 250
    TYPES = {
      "code" => /\Avarchar\(30\)\z/, "description" => /\Avarchar\(80\)\z/,
      "filename" => /\Avarchar\(48\)\z/, "smiley_set" => /\Avarchar\(48\)\z/,
      "smiley_row" => /\Atinyint(?:\(\d+\))? unsigned\z/, "hidden" => /\Atinyint(?:\(\d+\))? unsigned\z/,
      "smiley_order" => /\Asmallint(?:\(\d+\))? unsigned\z/,
      "variable" => /\Avarchar\(255\)\z/, "value" => /\Atext\z/
    }.freeze
    DEFINITION_ID = /\Asmallint(?:\(\d+\))? unsigned\z/
    MAPPING_ID = /\Asmallint(?:\(\d+\))?\z/

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native smiley catalog profile" unless ENGINES.include?(engine)
      super(ProtectedSmiley, issue: issue)
      @db, @engine = db, engine
    end

    private

    def capture?
      return false unless BoardMove.preserve_smiley_catalog? && SmileyRecord::ENGINES.include?(@engine)
      true
    end

    def source_rows(recheck: false)
      return enum_for(__method__, recheck: recheck) unless block_given?
      definitions = Set.new
      mapped = Set.new
      definition_fields = SmileyRecord::DEFINITION + (@engine == "smf20" ? ["filename"] : [])
      if schema?("smileys", definition_fields, ["id_smiley"], DEFINITION_ID, recheck: recheck)
        each_definition(definition_fields) do |id, fields|
          definitions << fields.fetch("id_smiley")
          yield record("definition", id, fields)
        end
      end
      if @engine == "smf21" && schema?("smiley_files", SmileyRecord::MAPPING, %w[id_smiley smiley_set], MAPPING_ID, recheck: recheck)
        orphaned = 0
        each_mapping do |id, fields|
          native_id = fields.fetch("id_smiley")
          definitions.include?(native_id) ? mapped.add(native_id) : orphaned += 1
          yield record("mapping", id, fields)
        end
        unless recheck
          missing = (definitions - mapped).size
          report("#{missing} native SMF smiley definitions have no file mapping; records retained privately") if missing.positive?
          report("#{orphaned} native SMF file mappings have no definition; records retained privately") if orphaned.positive?
        end
      end
      if schema?("settings", %w[variable value], ["variable"], nil, recheck: recheck)
        choices = SmileyRecord::SETTINGS.map { |name| "'#{name}'" }.join(",")
        @db.query("SELECT variable,value FROM {prefix}settings WHERE BINARY variable IN (#{choices}) ORDER BY BINARY variable").rows.each_with_index do |values, index|
          yield record("setting", index + 1, %w[variable value].zip(values).to_h)
        end
      end
    end

    def schema?(table, names, primary, id_type, recheck:)
      unless @db.table_names.include?(table)
        report("Native SMF #{table} table is absent") unless recheck
        return false
      end
      columns = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows
      relevant = columns.select { |column| names.include?(column.first) }
      unless relevant.map(&:first).sort == names.sort &&
          columns.select { |column| column[3] == "PRI" }.map(&:first).sort == primary.sort &&
          relevant.all? { |name, type, nullable, *| nullable == "NO" && (name == "id_smiley" ? id_type : TYPES.fetch(name)).match?(type.downcase) }
        raise Invalid, "Unexpected native SMF #{table} catalog schema"
      end
      if columns.size > names.size && !recheck
        report("Additional native SMF #{table} columns are outside the stock catalog")
      end
      true
    end

    def each_definition(fields)
      ordinal = 0
      cursor = nil
      loop do
        where = cursor ? "WHERE id_smiley>#{cursor}" : ""
        rows = @db.query("SELECT #{fields.join(',')} FROM {prefix}smileys #{where} ORDER BY id_smiley LIMIT #{BATCH}").rows
        rows.each do |values|
          ordinal += 1
          yield ordinal, fields.zip(values).to_h
        end
        break if rows.size < BATCH
        cursor = rows.last.first
      end
    end

    def each_mapping
      # Native sources may have a legacy non-UTF8 table collation. Compare
      # exact converted UTF8 bytes, which also define the portable key order.
      ordinal = 0
      cursor = nil
      order = "BINARY CONVERT(smiley_set USING utf8mb4)"
      loop do
        where = if cursor
          id, set = cursor
          "WHERE id_smiley>#{id} OR (id_smiley=#{id} AND #{order}>X'#{set.b.unpack1('H*')}')"
        else
          ""
        end
        rows = @db.query("SELECT id_smiley,smiley_set,filename FROM {prefix}smiley_files #{where} ORDER BY id_smiley,#{order} LIMIT #{BATCH}").rows
        rows.each do |values|
          ordinal += 1
          yield ordinal, SmileyRecord::MAPPING.zip(values).to_h
        end
        break if rows.size < BATCH
        cursor = rows.last.take(2)
      end
    end

    def record(kind, ordinal, fields)
      SmileyRecord.validate!({ "type" => "smiley_record", "catalog" => PLACEHOLDER, "engine" => @engine,
        "kind" => kind, "id" => ordinal, "fields" => fields })
    end
  end
end
