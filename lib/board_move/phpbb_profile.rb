require "cgi"
require "digest"
require "json"

module BoardMove
  # A phpBB custom field's definition, localized labels/options and dynamic
  # pf_* storage column together establish its meaning. Names alone do not.
  class PhpbbProfile
    TABLES = %w[profile_fields profile_fields_data profile_lang profile_fields_lang lang users].freeze
    BASE_FIELDS = %w[field_id field_name field_type field_ident field_length field_minlen field_maxlen
      field_novalue field_default_value field_validation field_required field_show_novalue field_show_on_reg
      field_show_on_vt field_show_profile field_hide field_no_view field_active field_order].freeze
    MODERN_FIELDS = %w[field_show_on_pm field_show_on_ml field_is_contact field_contact_desc field_contact_url].freeze
    BASE_FLAGS = %w[field_required field_show_novalue field_show_on_reg field_show_on_vt field_show_profile
      field_hide field_no_view field_active].freeze
    MODERN_FLAGS = %w[field_show_on_pm field_show_on_ml field_is_contact].freeze
    TRANSLATION_FIELDS = %w[field_id lang_id lang_name lang_explain lang_default_value].freeze
    OPTION_FIELDS = %w[field_id lang_id option_id field_type lang_value].freeze
    LANGUAGE_FIELDS = %w[lang_id lang_iso lang_dir].freeze
    TEXT_COLUMNS = %w[varchar tinytext text mediumtext longtext].freeze
    LEGACY_TYPES = %w[1 2 3 4 5 6].freeze
    MODERN_TYPES = %w[int string text bool dropdown date url googleplus].map { |type| "profilefields.type.#{type}" }.freeze
    TEXT_TYPES = %w[2 3 profilefields.type.string profilefields.type.text].freeze
    MULTILINE_TYPES = %w[3 profilefields.type.text].freeze
    MAX_VALUE = 256 * 1024
    KEY = /\A[a-zA-Z0-9_]{1,128}\z/
    LINK = %r{(?:(?<=[a-z0-9+.-]):\S|//\S|@[\p{L}\p{M}\p{N}-]|(?<=[\p{L}\p{M}\p{N}-])\.[\p{L}\p{M}]|(?:www|ftp)\.\S|\b(?:\d{1,3}\.){3}\d{1,3}\b)}i
    Definition = Struct.new(:key, :label, :fields, :translations, :options, :storage, :fingerprint, keyword_init: true)
    Context = Struct.new(:definitions, :data_columns, :member_language, keyword_init: true)
    class UnsupportedDefinition < StandardError; end

    def initialize(db, engine)
      raise Invalid, "Unsupported phpBB profile field engine" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      @db, @engine = db, engine
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      context = load_context(issue: issue)
      return unless context

      unlisted = context.data_columns.keys - ["user_id"] - context.definitions.keys.map { |key| column(key) }
      issue.call("profile", nil, "profile storage columns without usable field definitions omitted") if unlisted.any?
      context.definitions.each_value do |definition|
        eligible = restorable?(definition)
        issue.call("profile", nil, "profile field unavailable for automatic literal restoration; raw values retained") unless eligible
        each_value(definition, context.member_language) do |member, value, language|
          next if value.nil? || value == ""
          unless members.include?(member)
            issue.call("profile", member, "profile field owner unavailable; value omitted")
            next
          end
          text = value_text(value)
          unless valid_value?(text)
            issue.call("profile", member, "invalid or oversized profile field value omitted")
            next
          end
          if eligible && !literal_value?(definition, text)
            issue.call("profile", member, "profile value requires manual review for literal restoration; raw value retained")
          end
          yield({ "field" => definition.key, "label" => definition.label, "member" => member,
            "value" => text, "fingerprint" => definition.fingerprint, "personal" => own_visibility?(definition, language) })
        end
      end
    end

    def write(row, member:, issue:)
      key = row["field"]
      return omitted(row, issue, "invalid destination profile field or member") unless key.is_a?(String) && KEY.match?(key) && member.is_a?(Integer) && member > 1

      context = load_context(issue: issue, member: row["member"], key: key, required: true)
      return false unless context
      definition = context.definitions[key]
      unless definition && row["label"] == definition.label && row["fingerprint"] == definition.fingerprint
        return omitted(row, issue, "destination profile field definition does not match exactly")
      end
      return omitted(row, issue, "destination field is not an inactive literal text field") unless restorable?(definition)

      value = row["value"]
      unless valid_value?(value) && literal_value?(definition, value) && representable?(definition.storage, value)
        return omitted(row, issue, "profile value is unsafe, outside field constraints or unrepresentable")
      end
      begin
        @db.require_transactional!(TABLES)
      rescue Invalid
        return omitted(row, issue, "profile storage must be transactional")
      end
      unless @db.query("SELECT user_type FROM {prefix}users WHERE user_id=#{member} FOR UPDATE").rows == [[1]]
        return omitted(row, issue, "destination account is unavailable or not inactive")
      end

      name = column(key)
      rows = @db.query("SELECT `#{name}` FROM {prefix}profile_fields_data WHERE user_id=#{member} FOR UPDATE").rows
      if rows.one?
        current = rows.first.first
        return true if current == value
        return omitted(row, issue, "destination profile field already has a value") unless current.nil? || current == ""
        @db.update("profile_fields_data", "user_id", member, name => value)
      elsif rows.empty?
        attributes = new_profile_row(context, row, member, name, value, issue)
        return false unless attributes
        @db.insert("profile_fields_data", attributes)
      else
        return omitted(row, issue, "ambiguous destination profile data rows")
      end
      true
    end

    private

    def modern? = @engine != "phpbb30"
    def expected_fields = BASE_FIELDS + (modern? ? MODERN_FIELDS : [])
    def flags = BASE_FLAGS + (modern? ? MODERN_FLAGS : [])
    def column(key) = "pf_#{key}"

    def load_context(issue:, member: nil, key: nil, required: false)
      tables = @db.table_names
      unless (TABLES - tables).empty?
        if required || (tables & %w[profile_fields profile_fields_data]).any?
          issue.call("profile", member, "phpBB profile schema unavailable or incomplete; values omitted")
        end
        return
      end

      field_columns = columns("profile_fields")
      data_columns = columns("profile_fields_data")
      translations_columns = columns("profile_lang")
      options_columns = columns("profile_fields_lang")
      language_columns = columns("lang")
      unless contains?(field_columns, expected_fields) && contains?(translations_columns, TRANSLATION_FIELDS) &&
          contains?(options_columns, OPTION_FIELDS) && contains?(language_columns, LANGUAGE_FIELDS) &&
          data_columns.select { |_, definition| definition["key"] == "PRI" }.keys == ["user_id"]
        issue.call("profile", member, "phpBB profile definition or storage schema incomplete; values omitted")
        return
      end

      # Use the actual definition columns, including additional metadata, for
      # the digest. A new column can change privacy, rendering or validation.
      where = key ? " WHERE BINARY LOWER(field_ident)=BINARY #{sql_text(key.downcase)}" : ""
      field_rows = rows("profile_fields", field_columns.keys, "#{where} ORDER BY field_id")
      definitions = field_rows.group_by { |definition| definition["field_ident"].to_s.downcase }
      lang = @db.query("SELECT lang_id,lang_iso,lang_dir FROM {prefix}lang").rows.to_h do |id, iso, dir|
        [id, [iso, dir]]
      end
      ids = field_rows.map { |definition| Integer(definition.fetch("field_id")) }
      translations, options = if ids.empty?
        [{}, {}]
      else
        condition = " WHERE field_id IN (#{ids.join(',')})"
        [rows("profile_lang", translations_columns.keys, condition).group_by { |entry| entry["field_id"] },
          rows("profile_fields_lang", options_columns.keys, condition).group_by { |entry| entry["field_id"] }]
      end
      usable = {}
      definitions.each_value do |matches|
        row = matches.first
        ident = row["field_ident"]
        unless matches.one? && ident.is_a?(String) && KEY.match?(ident) && data_columns.key?(column(ident)) && valid_flags?(row)
          issue.call("profile", member, "ambiguous or invalid phpBB field definition; values omitted")
          next
        end
        localized = localize(translations.fetch(row["field_id"], []), lang)
        choices = localize(options.fetch(row["field_id"], []), lang)
        unless localized && choices
          issue.call("profile", member, "invalid profile field localization; values omitted")
          next
        end
        label = field_label(row, localized)
        storage = data_columns.fetch(column(ident))
        fingerprint = fingerprint(row, localized, choices, storage)
        unless label && fingerprint
          issue.call("profile", member, "invalid profile field metadata; values omitted")
          next
        end
        usable[ident] = Definition.new(key: ident, label: label, fields: row, translations: localized,
          options: choices, storage: storage, fingerprint: fingerprint)
      end
      Context.new(definitions: usable, data_columns: data_columns, member_language: columns("users").key?("user_lang"))
    rescue UnsupportedDefinition, ArgumentError
      issue.call("profile", member, "invalid phpBB profile metadata; values omitted")
      nil
    end

    def contains?(actual, needed) = (needed - actual.keys).empty?

    def columns(table)
      @db.query(<<~SQL).rows.to_h do |name, type, native_type, nullable, default, length, octets, charset, collation, column_key, extra|
        SELECT COLUMN_NAME,DATA_TYPE,COLUMN_TYPE,IS_NULLABLE,COLUMN_DEFAULT,CHARACTER_MAXIMUM_LENGTH,
          CHARACTER_OCTET_LENGTH,CHARACTER_SET_NAME,COLLATION_NAME,COLUMN_KEY,EXTRA
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' ORDER BY ORDINAL_POSITION
      SQL
        [name, { "type" => type, "native_type" => native_type, "nullable" => nullable,
          "default" => default, "length" => length, "octets" => octets, "charset" => charset,
          "collation" => collation, "key" => column_key, "extra" => extra }]
      end
    end

    def rows(table, fields, suffix)
      raise UnsupportedDefinition unless fields.all? { |field| KEY.match?(field) }
      @db.query("SELECT #{fields.map { |field| "`#{field}`" }.join(',')} FROM {prefix}#{table}#{suffix}").rows.map do |values|
        fields.zip(values).to_h
      end
    end

    def localize(entries, languages)
      localized = entries.map do |entry|
        language = languages[entry["lang_id"]]
        return unless language && language.all? { |part| part.is_a?(String) && part.valid_encoding? && !part.empty? }
        entry.except("field_id", "lang_id").merge("language" => language).sort.to_h
      end
      sorted = localized.sort_by { |entry| [entry.fetch("language"), entry.fetch("option_id", -1)] }
      sorted if sorted.map { |entry| [entry.fetch("language"), entry.fetch("option_id", -1)] }.uniq.size == sorted.size
    end

    def field_label(fields, localized)
      preferred = localized.find { |entry| entry.fetch("language").first == "en" } || localized.first
      text = value_text(preferred&.fetch("lang_name"))
      text = value_text(fields["field_name"]) if text.nil? || text.empty?
      text = fields["field_ident"].tr("_", " ") if text.nil? || text.empty?
      return unless valid_value?(text) && text.length <= 255
      label = CGI.unescapeHTML(text)
      label if valid_value?(label)
    end

    def fingerprint(fields, translations, options, storage)
      canonical = ["phpbb-profile/1", fields.except("field_id").sort.to_h, translations, options, storage.sort.to_h]
      Digest::SHA256.hexdigest(JSON.generate(canonical))
    rescue JSON::GeneratorError, ArgumentError
      nil
    end

    def each_value(definition, member_language)
      after = 0
      name = column(definition.key)
      language = member_language ? "u.user_lang" : "NULL"
      join = member_language ? " LEFT JOIN {prefix}users u ON u.user_id=d.user_id" : ""
      loop do
        values = @db.query(<<~SQL).rows
          SELECT d.user_id,d.`#{name}`,#{language} FROM {prefix}profile_fields_data d#{join}
          WHERE d.user_id>#{after} AND d.`#{name}` IS NOT NULL ORDER BY d.user_id LIMIT 100
        SQL
        break if values.empty?
        values.each { |row| yield(*row) }
        after = Integer(values.last.first)
      end
    end

    def value_text(value)
      return value.to_s if value.is_a?(Integer)
      return unless value.is_a?(String)
      return value.dup.force_encoding(Encoding::UTF_8) if value.encoding == Encoding::BINARY
      value.encode(Encoding::UTF_8)
    rescue EncodingError
      nil
    end

    def valid_value?(value)
      value.is_a?(String) && value.valid_encoding? && !value.empty? && !value.include?("\0") && value.bytesize <= MAX_VALUE
    end

    def valid_flags?(definition) = flags.all? { |flag| [0, 1].include?(definition[flag]) }

    def own_visibility?(definition, language)
      fields = definition.fields
      types = modern? ? MODERN_TYPES : LEGACY_TYPES
      fields["field_active"] == 1 && fields["field_show_profile"] == 1 && types.include?(fields["field_type"].to_s) &&
        (fields.keys - expected_fields).empty? && visible_storage?(definition) && language.is_a?(String) &&
        definition.translations.any? { |entry| entry.fetch("language").first == language }
    end

    def visible_storage?(definition)
      type = definition.fields["field_type"].to_s
      storage = definition.storage
      return false unless storage["extra"].to_s.empty?
      if %w[1 4 5 profilefields.type.int profilefields.type.bool profilefields.type.dropdown].include?(type)
        %w[tinyint smallint mediumint int bigint].include?(storage["type"])
      else
        (TEXT_COLUMNS + ["char"]).include?(storage["type"])
      end
    end

    def restorable?(definition)
      fields = definition.fields
      fields["field_active"] == 0 && (fields.keys - expected_fields).empty? && TEXT_TYPES.include?(fields["field_type"].to_s) &&
        text_storage?(definition.storage) && definition.translations.any? &&
        (!modern? || (fields["field_is_contact"] == 0 && fields["field_contact_url"] == "" && fields["field_contact_desc"] == ""))
    end

    def text_storage?(storage) = TEXT_COLUMNS.include?(storage["type"]) && storage["extra"].to_s.empty?

    def literal_value?(definition, value)
      fields = definition.fields
      decoded = CGI.unescapeHTML(value)
      return false unless decoded.valid_encoding?
      return false if [value, decoded].any? { |text| text.match?(/[<>\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/) || LINK.match?(text) }
      return false if !MULTILINE_TYPES.include?(fields["field_type"].to_s) && decoded.match?(/[\r\n]/)
      return false if decoded.strip.empty? && fields["field_required"] == 1
      min, max = fields.values_at("field_minlen", "field_maxlen").map { |limit| native_length(limit) }
      return false unless min && max && decoded.length >= min && (max.zero? || decoded.length <= max)

      # Never execute a native/custom PCRE expression on imported content.
      # Free-text fields and the standard simple ASCII validation choices
      # can be checked without interpreting an arbitrary expression.
      validation = fields["field_validation"].to_s.gsub("\\\\", "\\")
      case validation
      when "", ".*" then true
      when "[0-9]+" then /\A[0-9]+\z/.match?(value)
      when "[a-zA-Z0-9]+" then /\A[a-zA-Z0-9]+\z/.match?(value)
      when "[\\w]+" then /\A[\w]+\z/.match?(value)
      when "[a-zA-Z0-9.]+" then /\A[a-zA-Z0-9.]+\z/.match?(value)
      else false
      end
    end

    def native_length(value)
      return 0 if value == ""
      Integer(value, 10) if value.is_a?(String) && /\A\d+\z/.match?(value)
    end

    def representable?(storage, value)
      limit, octets, charset = storage.values_at("length", "octets", "charset")
      return false unless limit && octets && value.length <= limit.to_i && value.bytesize <= octets.to_i
      return true if charset == "utf8mb4"
      return value.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset&.match?(/\A[a-zA-Z0-9_]+\z/)

      @db.query("SELECT CONVERT(CONVERT(#{sql_text(value)} USING #{charset}) USING utf8mb4)").rows.dig(0, 0) == value
    end

    def new_profile_row(context, row, member, field, value, issue)
      attributes = { "user_id" => member, field => value }
      required = context.data_columns.reject do |name, storage|
        attributes.key?(name) || storage["nullable"] == "YES" || !storage["default"].nil? || !storage["extra"].to_s.empty?
      end
      if required.any?
        # A stock installation has NOT NULL text fields with no SQL default.
        # Initialise only genuinely blank fields on this newly mapped inactive
        # account. Never alter another field on an existing profile row.
        complete = load_context(issue: issue, member: row["member"], required: true)
        return unless complete
        required.each_key do |name|
          definition = complete.definitions[name.delete_prefix("pf_")]
          unless name.start_with?("pf_") && definition && blank_field?(definition)
            omitted(row, issue, "destination profile row requires nonblank or unsupported defaults; value omitted")
            return nil
          end
          attributes[name] = ""
        end
      end
      attributes
    end

    def blank_field?(definition)
      fields = definition.fields
      text_storage?(definition.storage) && TEXT_TYPES.include?(fields["field_type"].to_s) &&
        (fields.keys - expected_fields).empty? &&
        fields["field_required"] == 0 && fields["field_show_novalue"] == 0 &&
        fields["field_default_value"] == "" && fields["field_novalue"] == "" &&
        definition.translations.any? && definition.translations.all? { |entry| entry["lang_default_value"] == "" }
    end

    def sql_text(value) = "CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4)"

    def omitted(row, issue, reason)
      issue.call("profile", row["member"], reason)
      false
    end
  end
end
