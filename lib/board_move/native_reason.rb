require_relative "native_catalog"
require_relative "protected_reason"
require_relative "utf8_mediumtext"

module BoardMove
  # Preserve only stock report-choice catalogs. Historical reports themselves
  # are separate, and importing these snapshots never enables report options.
  class NativeReason < NativeCatalog
    BATCH = 24
    private_constant :BATCH

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native reporting reason profile" unless ENGINES.include?(engine)
      super(ProtectedReason, issue: issue)
      @db, @engine = db, engine
      @table, @key, @fields = if engine == "mybb18"
        ["reportreasons", "rid", ReasonRecord::MYBB_FIELDS]
      elsif ReasonRecord::PHPBB.include?(engine)
        ["reports_reasons", "reason_id", ReasonRecord::PHP_FIELDS]
      end
    end

    private

    def capture?
      BoardMove.preserve_reasons? && @table && complete_schema?
    end

    def complete_schema?
      unless @db.table_names.include?(@table)
        report("Native reporting reason table is absent")
        return false
      end
      columns = @db.query("SHOW FULL COLUMNS FROM {prefix}#{@table}").rows
      types = if @engine == "mybb18"
        { "rid" => /\Aint(?:\([0-9]+\))? unsigned\z/, "title" => /\Avarchar\(250\)\z/, "appliesto" => /\Avarchar\(250\)\z/,
          "extra" => /\Atinyint(?:\([0-9]+\))?\z/, "disporder" => /\Asmallint(?:\([0-9]+\))? unsigned\z/ }
      else
        { "reason_id" => /\Asmallint(?:\([0-9]+\))? unsigned\z/, "reason_title" => /\Avarchar\(255\)\z/,
          "reason_description" => /\Amediumtext\z/, "reason_order" => /\Asmallint(?:\([0-9]+\))? unsigned\z/ }
      end
      unless columns.map(&:first).sort == types.keys.sort && columns.select { |column| column[4] == "PRI" }.map(&:first) == [@key] &&
          columns.all? { |name, type, _collation, nullable, *| nullable == "NO" && types.fetch(name).match?(type.downcase) }
        raise Invalid, "Unexpected native reporting reason schema"
      end
      # Stock phpBB MySQL tables store Unicode encoded in UTF-8. Require that
      # representation for byte slicing, rather than recoding a whole mediumtext
      # value for every part or guessing a legacy binary field's character set.
      if @engine != "mybb18" && columns.any? { |name, _, collation, *| %w[reason_title reason_description].include?(name) && !collation.to_s.start_with?("utf8") }
        raise Invalid, "Unsupported phpBB reporting reason text encoding"
      end
      true
    end

    def source_rows(recheck: false)
      return enum_for(__method__, recheck: recheck) unless block_given?
      return if recheck && !complete_schema?
      last = nil
      size = "OCTET_LENGTH(reason_description)"
      columns = if @engine == "mybb18"
        ([@key] + @fields).join(",")
      else
        "reason_id,reason_title,reason_order,#{size},IF(#{size}<=#{ReasonRecord::PART_BYTES},reason_description,NULL)"
      end
      loop do
        where = last.nil? ? "" : " WHERE #{@key}>#{last}"
        values = @db.query("SELECT #{columns} FROM {prefix}#{@table}#{where} ORDER BY #{@key} LIMIT #{BATCH}").rows
        values.each do |id, *data|
          unless id.is_a?(Integer) && id.between?(0, @engine == "mybb18" ? ReasonRecord::U32.end : ReasonRecord::U16.end) &&
              (last.nil? || id > last)
            raise Invalid, "Invalid native reporting reason cursor"
          end
          last = id
          if @engine == "mybb18"
            yield record("reason", id, @fields.zip(data).to_h)
          else
            phpbb_reason(id, data) { |row| yield row }
          end
        end
        break if values.size < BATCH
      end
    end

    def phpbb_reason(id, values)
      title, order, bytes, body = values
      unless bytes.is_a?(Integer) && bytes.between?(0, ReasonRecord::MAX_DESCRIPTION)
        raise Invalid, "Native reporting reason description exceeds archive capacity"
      end
      fields = { "reason_title" => title, "reason_description" => body, "reason_order" => order }
      if bytes > ReasonRecord::PART_BYTES
        # Each yielded part holds only a bounded UTF-8 byte slice. The parent
        # can follow the children because catalog validation is order independent.
        fields["reason_description"] = ""
        fields["description_bytes"] = bytes
        fields["description_parts"] = each_description_part(id, bytes) { |row| yield row }
      elsif !body.is_a?(String) || body.bytesize != bytes
        raise Invalid, "Native reporting reason description changed or has invalid encoding"
      end
      yield record("reason", id, fields)
    end

    def each_description_part(id, total)
      fetch = lambda do |offset, length|
        rows = @db.query(<<~SQL).rows
          SELECT SUBSTRING(CAST(reason_description AS BINARY),#{offset},#{length}),
            OCTET_LENGTH(reason_description)
          FROM {prefix}reports_reasons WHERE reason_id=#{id}
        SQL
        rows.one? ? rows.first : [nil, nil]
      end
      Utf8Mediumtext.each_part(total, fetch: fetch, label: "reporting reason") do |part, text|
        yield record("description", id * ReasonRecord::PART_FACTOR + part,
          { "reason_id" => id, "part" => part, "text" => text })
      end
    end

    def record(kind, id, fields)
      ReasonRecord.validate!({ "type" => ProtectedReason.type, "catalog" => PLACEHOLDER, "engine" => @engine,
        "kind" => kind, "id" => id, "fields" => fields })
    end
  end
end
