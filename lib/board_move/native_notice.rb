require_relative "native_catalog"
require_relative "protected_notice"
require_relative "native_notice_restore"

module BoardMove
  class NativeNotice < NativeCatalog
    attr_reader :restoration

    KEYS = {
      "contact_admin_info" => "text", "contact_admin_info_uid" => "uid",
      "contact_admin_info_bitfield" => "bitfield", "contact_admin_info_flags" => "flags"
    }.freeze
    private_constant :KEYS

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native contact notice profile" unless ENGINES.include?(engine)
      super(ProtectedNotice, issue: issue)
      @db, @engine = db, engine
    end

    def apply(package, history:)
      @restoration = nil
      return super unless BoardMove.restore_notices?
      unless NoticeRecord::ENGINES.include?(@engine)
        raise Invalid, "Native contact notice restoration is unavailable for this profile"
      end
      catalog = BoardMove.notice_catalog
      raise Invalid, "Choose NOTICE_CATALOG before restoring a contact notice" unless catalog
      unless %w[config config_text].all? { |table| @db.table_names.include?(table) }
        raise Invalid, "Native contact notice tables are missing"
      end
      @db.require_transactional!(%w[config config_text])
      restore = NativeNoticeRestore.new(@db, @engine, catalog: catalog, keys: KEYS, text_columns: text_schema!)
      restore.prepare!(package)
      super
      unless Array(@approval_input).any? { |id, digest, _| id == catalog && digest == restore.catalog_digest }
        raise Invalid, "Selected contact notice changed during archive review"
      end
      restore.apply!
      @approval_input = [@approval_input, restore.approval_input]
      @restoration = restore.restoration
    end

    private

    def capture?
      BoardMove.preserve_notices? && NoticeRecord::ENGINES.include?(@engine) && complete_schema?
    end

    def complete_schema?
      unless @db.table_names.include?("config_text")
        report("Native contact notice table is absent")
        return false
      end
      text_schema!
      true
    end

    def text_schema!
      columns = @db.query("SHOW FULL COLUMNS FROM {prefix}config_text").rows
      types = { "config_name" => /\Avarchar\(255\)\z/, "config_value" => /\Amediumtext\z/ }
      unless columns.map(&:first).sort == types.keys.sort && columns.select { |column| column[4] == "PRI" }.map(&:first) == ["config_name"] &&
          columns.all? { |name, type, collation, nullable, *| nullable == "NO" && types.fetch(name).match?(type.downcase) && collation.to_s.start_with?("utf8") }
        raise Invalid, "Unexpected native contact notice schema or text encoding"
      end
      columns
    end

    def source_rows(recheck: false)
      return enum_for(__method__, recheck: recheck) unless block_given?
      return if recheck && !complete_schema?
      names = KEYS.keys.map { |name| "'#{name}'" }.join(",")
      size = "OCTET_LENGTH(config_value)"
      rows = @db.query(<<~SQL).rows
        SELECT config_name, #{size}, IF(#{size}<=#{NoticeRecord::PART_BYTES},config_value,NULL)
        FROM {prefix}config_text WHERE BINARY config_name IN (#{names}) ORDER BY config_name
      SQL
      if rows.empty?
        report("Native contact notice fields are absent") unless recheck
        return
      end
      unless rows.map(&:first).sort == KEYS.keys.sort
        raise Invalid, "Incomplete native contact notice parser fields"
      end
      lengths = {}
      fields = {}
      rows.each do |name, bytes, value|
        key = KEYS.fetch(name)
        raise Invalid, "Unsupported native contact notice size" unless bytes.is_a?(Integer) && bytes.between?(0, NoticeRecord::MAX_BYTES)
        if key != "text" || bytes <= NoticeRecord::PART_BYTES
          unless value.is_a?(String) && value.bytesize == bytes
            raise Invalid, "Unexpected native contact notice parser value"
          end
        end
        lengths[key] = bytes
        fields[key] = value
      end
      total = lengths.fetch("text")
      return if total.zero?
      fields["enabled"] = enabled(recheck: recheck)
      if total > NoticeRecord::PART_BYTES
        fields["text"] = ""
        fields["bytes"] = total
        fields["parts"] = each_notice_part(total) { |row| yield row }
      end
      yield record("notice", 1, fields)
    end

    def enabled(recheck: false)
      if @db.table_names.include?("config")
        columns = @db.query("SHOW COLUMNS FROM {prefix}config").rows.map(&:first)
        if %w[config_name config_value].all? { |field| columns.include?(field) }
          rows = @db.query("SELECT config_value FROM {prefix}config WHERE BINARY config_name='contact_admin_form_enable'").rows
          return rows.first.first.to_i if rows.one? && %w[0 1].include?(rows.first.first)
        end
      end
      report("Native contact form enable state is unavailable or unrecognized") unless recheck
      nil
    end

    def each_notice_part(total)
      fetch = lambda do |offset, length|
        rows = @db.query(<<~SQL).rows
          SELECT SUBSTRING(CAST(config_value AS BINARY),#{offset},#{length}), OCTET_LENGTH(config_value)
          FROM {prefix}config_text WHERE BINARY config_name='contact_admin_info'
        SQL
        rows.one? ? rows.first : [nil, nil]
      end
      Utf8Mediumtext.each_part(total, fetch: fetch, label: "contact notice") do |part, text|
        yield record("part", part, { "text" => text })
      end
    end

    def record(kind, id, fields)
      NoticeRecord.validate!({ "type" => ProtectedNotice.type, "catalog" => PLACEHOLDER, "engine" => @engine,
        "kind" => kind, "id" => id, "fields" => fields })
    end
  end
end
