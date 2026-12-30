require "digest"
require_relative "protected_notice"

module BoardMove
  # Restore an approved source tuple only into an empty stock, disabled phpBB
  # contact page. This never changes the contact form's enable flag or address.
  class NativeNoticeRestore
    BLANK_METADATA = { "contact_admin_info_uid" => "", "contact_admin_info_bitfield" => "", "contact_admin_info_flags" => "7" }.freeze
    private_constant :BLANK_METADATA

    attr_reader :approval_input, :restoration, :catalog_digest

    def initialize(db, engine, catalog:, keys:, text_columns:)
      @db, @engine, @catalog, @keys = db, engine, catalog, keys
      @text_schema = schema_signature(text_columns)
      @charset = value_charset(text_columns)
    end

    def prepare!(package)
      index = CatalogIndex.new(ProtectedNotice)
      parts = {}
      notice = nil
      package.each do |row|
        next unless row["type"] == "notice_record" && row["catalog"] == @catalog
        NoticeRecord.validate!(row)
        raise Invalid, "Selected contact notice belongs to another phpBB version" unless row["engine"] == @engine
        index.add(row)
        if row["kind"] == "notice"
          notice = row.fetch("fields")
        else
          parts[row.fetch("id")] = row.dig("fields", "text")
        end
      end
      raise Invalid, "Selected contact notice catalog is missing" unless notice
      @catalog_digest = index.hashes.fetch(@catalog)
      @chunks = notice.key?("parts") ? parts.sort.map(&:last) : [notice.fetch("text")]
      @metadata = @keys.except("contact_admin_info").transform_values { |key| notice.fetch(key) }
      if @charset != "utf8mb4" && @chunks.any? { |text| text.match?(/[\u{10000}-\u{10ffff}]/) }
        raise Invalid, "Contact notice text cannot be represented in the native character set"
      end
      @desired = tuple_signature(@chunks, @metadata)
      @policy = locked_policy
      @before = locked_tuple
      blank = tuple_signature([""], BLANK_METADATA)
      @decision = if @before == @desired
        verify_tuple!(@chunks, @metadata)
        :matched
      elsif @before == blank
        verify_tuple!([""], BLANK_METADATA)
        :inserted
      else
        raise Invalid, "Destination contact notice differs from the selected catalog and stock defaults"
      end
      @approval_input = [@catalog, @engine, @policy, @text_schema, @charset, @before.sort, @desired.sort, @decision]
    end

    def apply!
      unless locked_policy == @policy && locked_tuple == @before
        raise Invalid, "Destination contact notice or form setting changed during restoration"
      end
      if @decision == :inserted
        write_body!
        @metadata.each do |key, value|
          @db.query("UPDATE {prefix}config_text SET config_value=#{literal(value)} WHERE BINARY config_name='#{key}'")
        end
      end
      unless locked_tuple == @desired && locked_policy == @policy &&
          schema_signature(@db.query("SHOW FULL COLUMNS FROM {prefix}config_text").rows) == @text_schema
        raise Invalid, "Native contact notice or disabled form did not survive exact restoration"
      end
      verify_tuple!(@chunks, @metadata)
      @restoration = { catalog: @catalog, inserted: @decision == :inserted ? 1 : 0,
        matched: @decision == :matched ? 1 : 0, conflicts: 0, skipped: 0 }
    end

    private

    def schema_signature(columns) = columns.map { |column| column.first(5) }.sort_by(&:first)

    def value_charset(columns)
      collation = columns.find { |column| column.first == "config_value" }&.fetch(2)
      case collation.to_s
      when /\Autf8mb4_/ then "utf8mb4"
      when /\Autf8(?:mb3)?_/ then "utf8mb3"
      else raise Invalid, "Unsupported native contact notice character set"
      end
    end

    def locked_policy
      columns = @db.query("SHOW FULL COLUMNS FROM {prefix}config").rows
      types = { "config_name" => /\Avarchar\(255\)\z/, "config_value" => /\Avarchar\(255\)\z/,
        "is_dynamic" => /\Atinyint(?:\([0-9]+\))? unsigned\z/ }
      unless columns.map(&:first).sort == types.keys.sort && columns.select { |column| column[4] == "PRI" }.map(&:first) == ["config_name"] &&
          columns.all? { |name, type, _, nullable, *| nullable == "NO" && types.fetch(name).match?(type.downcase) }
        raise Invalid, "Unexpected native contact form configuration schema"
      end
      result = @db.query(<<~SQL)
        SELECT config_name, config_value FROM {prefix}config
        WHERE config_name IN ('version','contact_admin_form_enable') ORDER BY config_name FOR UPDATE
      SQL
      raise Invalid, "Native contact notice restoration requires a write transaction" unless result.in_transaction?
      rows = result.rows
      unless rows.map(&:first).sort == %w[contact_admin_form_enable version]
        raise Invalid, "Native contact form policy fields are missing or ambiguous"
      end
      values = rows.to_h
      version = values.fetch("version")
      expected = "3.#{@engine[-1]}"
      unless version.is_a?(String) && /\A#{Regexp.escape(expected)}\.[0-9]+\z/.match?(version)
        raise Invalid, "Native contact notice destination version does not match the selected phpBB profile"
      end
      raise Invalid, "Disable the native contact form before restoring its notice" unless values.fetch("contact_admin_form_enable") == "0"
      [schema_signature(columns), version, "0"]
    end

    def tuple_signature(chunks, metadata)
      digest = Digest::SHA256.new
      size = 0
      chunks.each do |text|
        digest.update(text)
        size += text.bytesize
      end
      metadata.transform_values { |value| [value.bytesize, Digest::SHA256.hexdigest(value)] }
        .merge("contact_admin_info" => [size, digest.hexdigest])
    end

    def locked_tuple
      keys = @keys.keys.map { |key| "'#{key}'" }.join(",")
      result = @db.query(<<~SQL)
        SELECT config_name, OCTET_LENGTH(config_value), LOWER(SHA2(CAST(config_value AS BINARY),256))
        FROM {prefix}config_text WHERE config_name IN (#{keys}) ORDER BY config_name FOR UPDATE
      SQL
      rows = result.rows
      unless result.in_transaction? && rows.map(&:first).sort == @keys.keys.sort &&
          rows.all? { |_, size, hash| size.is_a?(Integer) && size.between?(0, NoticeRecord::MAX_BYTES) && hash.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(hash) }
        raise Invalid, "Native contact notice fields are missing, ambiguous or unreadable"
      end
      rows.to_h { |key, size, hash| [key, [size, hash]] }
    end

    def verify_tuple!(chunks, metadata)
      keys = metadata.keys.map { |key| "'#{key}'" }.join(",")
      rows = @db.query(<<~SQL).rows
        SELECT config_name, CAST(config_value AS BINARY) FROM {prefix}config_text
        WHERE config_name IN (#{keys}) ORDER BY config_name FOR UPDATE
      SQL
      unless rows.map(&:first).sort == metadata.keys.sort && rows.all? { |key, value| value.is_a?(String) && value.b == metadata.fetch(key).b }
        raise Invalid, "Native contact notice parser fields did not match exactly"
      end
      offset = 1
      chunks.each do |text|
        native = @db.query(<<~SQL).rows
          SELECT SUBSTRING(CAST(config_value AS BINARY),#{offset},#{text.bytesize})
          FROM {prefix}config_text WHERE BINARY config_name='contact_admin_info' FOR UPDATE
        SQL
        unless native.size == 1 && native.dig(0, 0).is_a?(String) && native[0][0].b == text.b
          raise Invalid, "Native contact notice text did not match exactly"
        end
        offset += text.bytesize
      end
    end

    # Assemble the bounded native value in this connection before updating the
    # table. Otherwise a 16 MiB notice would create 129 increasingly large
    # InnoDB row versions. Clear the variable even if concatenation fails.
    def write_body!
      @db.query("SET @rubyboard_notice_text=#{literal('')}")
      @chunks.each do |text|
        @db.query("SET @rubyboard_notice_text=CONCAT(@rubyboard_notice_text,#{literal(text)})")
      end
      ready = @db.query("SELECT OCTET_LENGTH(@rubyboard_notice_text), LOWER(SHA2(CAST(@rubyboard_notice_text AS BINARY),256))").rows
      unless ready == [@desired.fetch("contact_admin_info")]
        raise Invalid, "Native contact notice could not be assembled exactly"
      end
      @db.query("UPDATE {prefix}config_text SET config_value=@rubyboard_notice_text WHERE BINARY config_name='contact_admin_info'")
    ensure
      @db.query("SET @rubyboard_notice_text=NULL")
    end

    def literal(text) = "CONVERT(X'#{text.unpack1('H*')}' USING #{@charset})"
  end
end
