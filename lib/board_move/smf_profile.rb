require "cgi"
require "digest"
require "json"

module BoardMove
  # Conventional SMF custom field definitions live in custom_fields. Their
  # saved values use themes, with id_theme=1, and are already HTML-escaped
  # native strings. A field definition alone never grants restoration.
  class SmfProfile
    TYPES = %w[text textarea select radio check].freeze
    TEXT_FIELDS = %w[col_name field_name field_desc field_type field_options mask show_profile default_value enclose].freeze
    NUMBER_FIELDS = %w[field_length show_reg show_display private active bbc can_search placement field_order show_mlist].freeze
    MAX_VALUE = 256 * 1024
    NATIVE_FIELD = /\Acust_[a-zA-Z0-9_-]{1,7}\z/

    def initialize(db, engine)
      raise Invalid, "Unsupported SMF profile" unless %w[smf20 smf21].include?(engine)
      @db, @engine = db, engine
    end

    def read(members:, issue:)
      tables = @db.table_names
      unless tables.include?("themes")
        issue.call("profile", nil, "SMF custom fields exist without the theme-value table") if tables.include?("custom_fields")
        return
      end
      defined = tables.include?("custom_fields")
      definitions = defined ? definition_rows.to_h { |row| [row.fetch("col_name"), row] } : {}
      condition = "LEFT(t.variable,5)='cust_'"
      if defined
        condition = "(#{condition} OR EXISTS (SELECT 1 FROM {prefix}custom_fields c WHERE c.col_name=t.variable))"
      end
      after = nil
      loop do
        cursor = after ? "AND (t.id_member,t.id_theme,t.variable) > (#{after[0]},#{after[1]},#{sql_string(after[2])})" : ""
        rows = @db.query(<<~SQL).rows
          SELECT t.id_member,t.id_theme,t.variable,t.value FROM {prefix}themes t
          WHERE t.id_member>0 AND OCTET_LENGTH(t.value)>0 AND #{condition} #{cursor}
          ORDER BY t.id_member,t.id_theme,t.variable LIMIT 250
        SQL
        break if rows.empty?
        rows.each do |member, theme, col, value|
          unless members.include?(member)
            issue.call("profile", member, "custom field owner unavailable; value omitted")
            next
          end
          unless value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, MAX_VALUE) && !value.include?("\0") && col.is_a?(String) && col.valid_encoding?
            issue.call("profile", member, "invalid or oversized custom field value; omitted")
            next
          end
          definition = definitions[col]
          ordinary = theme == 1 && NATIVE_FIELD.match?(col) && definition && valid_definition?(definition)
          safe = ordinary && safe_definition?(definition) && safe_value?(definition, value)
          unless ordinary && safe
            reason = if !definition
              "custom field definition unavailable; value retained as private evidence"
            elsif theme != 1 || !NATIVE_FIELD.match?(col)
              "nonstandard custom field scope or name; value retained as private evidence"
            else
              "unsupported definition, rendering or value; retained as private evidence"
            end
            issue.call("profile", member, reason)
          end
          label = label_for(definition, col)
          label = "#{label} (theme #{theme})" if theme != 1
          yield({ "field" => field_key(col, theme), "label" => label[0, 255], "member" => member,
            "value" => value, "fingerprint" => fingerprint(definition || { "orphan" => col }, theme),
            "personal" => !!(ordinary && definition["active"] == 1 && [0, 1, 2].include?(definition["private"]) &&
              definition["bbc"].zero? && definition["enclose"].empty? && safe_value?(definition, value)) })
        end
        after = rows.last.first(3)
      end
    end

    # The caller only invokes this after the operator enables profile restore
    # and maps the recipient to a new native account. Refuse mismatched fields,
    # all public surfaces, stale post-display configuration and existing values.
    def write(row, member:, issue:)
      return omitted(row, issue, "native custom field tables unavailable") unless (%w[custom_fields themes members settings] - @db.table_names).empty?
      col = native_key(row["field"])
      return omitted(row, issue, "no matching conventional custom field") unless col
      definition = definition_rows(col, lock: true).first
      unless definition && definition["col_name"] == col && valid_definition?(definition) &&
          fingerprint(definition, 1) == row["fingerprint"] && label_for(definition, col) == row["label"]
        return omitted(row, issue, "native custom field definition differs or is missing")
      end
      unless [2, 3].include?(definition["private"]) && definition.values_at("show_reg", "show_display", "show_mlist", "can_search").all?(&:zero?) &&
          safe_definition?(definition) && display_cache_safe?(col)
        return omitted(row, issue, "native field visibility or rendering has not been made private and safe")
      end
      value = row["value"]
      unless value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, MAX_VALUE) &&
          safe_value?(definition, value) && value_fits?(value)
        return omitted(row, issue, "custom field value cannot be safely represented on the destination")
      end
      unless member.is_a?(Integer) && member.between?(1, 8_388_607) && @db.query("SELECT id_member FROM {prefix}members WHERE id_member=#{member}").rows.any?
        return omitted(row, issue, "mapped native account unavailable")
      end
      if @db.query("SELECT id_theme FROM {prefix}themes WHERE id_member=#{member} AND variable=#{sql_string(col)} FOR UPDATE").rows.any?
        return omitted(row, issue, "native account already has a value for this field; left intact")
      end
      @db.require_transactional!(%w[custom_fields themes settings])
      @db.insert("themes", id_member: member, id_theme: 1, variable: col, value: value)
      true
    end

    private

    def definition_rows(col = nil, lock: false)
      keys = TEXT_FIELDS + NUMBER_FIELDS
      columns = keys.map do |key|
        @engine == "smf20" && %w[field_order show_mlist].include?(key) ? "0" : "`#{key}`"
      end
      where = col ? "WHERE col_name=#{sql_string(col)}" : ""
      @db.query("SELECT #{columns.join(',')} FROM {prefix}custom_fields #{where} ORDER BY id_field#{' FOR UPDATE' if lock}").rows.map do |values|
        keys.zip(values).to_h
      end
    end

    def field_key(col, theme)
      base = if /\Acust_[a-zA-Z0-9_]{1,7}\z/.match?(col)
        col
      elsif col.bytesize <= 12
        "smf_hex_#{col.unpack1('H*')}"
      else
        "smf_key_#{Digest::SHA256.hexdigest(col)}"
      end
      theme == 1 ? base : "theme_#{theme}_#{base}"
    end
    public :field_key

    def native_key(field)
      return unless field.is_a?(String)
      col = if /\Asmf_hex_(?:[a-f0-9]{2}){1,12}\z/.match?(field)
        [field.delete_prefix("smf_hex_")].pack("H*").force_encoding("UTF-8")
      else
        field
      end
      col if col.valid_encoding? && NATIVE_FIELD.match?(col) && field_key(col, 1) == field
    end

    def label_for(definition, col)
      raw = definition&.fetch("field_name", nil)
      label = raw.is_a?(String) && raw.valid_encoding? ? CGI.unescapeHTML(raw).gsub(/[[:cntrl:]]/, " ").strip : ""
      if (token = /\A\{([a-zA-Z0-9_]+)\}\z/.match(label))
        label = token[1].tr("_", " ").capitalize
      end
      label = col.gsub(/[[:cntrl:]]/, " ").strip if label.empty?
      label.empty? ? "Custom field" : label[0, 255]
    end

    def fingerprint(definition, theme)
      normalized = definition.sort.to_h.transform_values do |value|
        value.is_a?(String) && !value.valid_encoding? ? { "hex" => value.unpack1("H*") } : value
      end
      Digest::SHA256.hexdigest(JSON.generate(["smf_custom_field", theme, normalized]))
    end

    def valid_definition?(definition)
      TEXT_FIELDS.all? { |key| definition[key].is_a?(String) && definition[key].valid_encoding? } &&
        NUMBER_FIELDS.all? { |key| definition[key].is_a?(Integer) }
    end

    def safe_definition?(definition)
      type = definition["field_type"]
      return false unless TYPES.include?(type) && [0, 1].include?(definition["active"]) && (0..3).include?(definition["private"]) &&
        definition["bbc"].zero? && definition["enclose"].empty? && %w[none account forumprofile theme].include?(definition["show_profile"]) &&
        definition["field_length"].between?(0, 32_767) && ["", "none", "nohtml", "number"].include?(definition["mask"])
      return false unless literal?(definition["field_name"]) && literal?(definition["field_desc"], multiline: true)
      default = definition["default_value"]
      case type
      when "check"
        ["", "0", "1"].include?(default)
      when "select", "radio"
        options = definition["field_options"].split(",", -1)
        options.any? && options.uniq.size == options.size && options.all? { |option| !option.empty? && literal?(option) } &&
          (default.empty? || options.include?(default))
      when "textarea"
        default.empty? || /\A[1-9]\d{0,2},[1-9]\d{0,2}\z/.match?(default)
      else
        default.empty?
      end
    end

    def safe_value?(definition, value)
      case definition["field_type"]
      when "check" then %w[0 1].include?(value)
      when "select", "radio" then definition["field_options"].split(",", -1).include?(value) && literal?(value)
      when "text", "textarea"
        return false unless literal?(value, multiline: definition["field_type"] == "textarea")
        if definition["field_type"] == "text" && definition["mask"] == "number"
          return false unless /\A-?(?:0|[1-9]\d{0,9})\z/.match?(value) && value.to_i.between?(-2_147_483_648, 2_147_483_647)
        end
        length = definition["field_length"]
        length.zero? || CGI.unescapeHTML(value).gsub("&nbsp;", " ").length <= length
      else false
      end
    end

    # SMF 2.1 unescapes some entities before interpolating values in its edit
    # controls. Exclude active markup, quoted-attribute terminators, language
    # tokens and nested/unknown entity representations. Keep raw safe values.
    def literal?(value, multiline: false)
      decoded = CGI.unescapeHTML(value).gsub("&nbsp;", " ")
      text = multiline ? decoded.delete("\r\n\t") : decoded
      !text.match?(/[<>"{}[:cntrl:]\u2028\u2029]/) && !decoded.match?(/&(?:\#|[a-zA-Z])[^;\s]*;/) &&
        !value.gsub(/&(?:amp|apos|nbsp);|&#0?39;/, "").include?("&")
    end

    # Native displayFields is a cache independent of custom_fields.private.
    # The 2.0 cache uses PHP serialization, whose field keys occur literally.
    # No PHP data is deserialized or executed here. SMF 2.1 uses JSON, which
    # may escape ASCII keys; decode it before checking its field names.
    def display_cache_safe?(col)
      value = @db.query("SELECT value FROM {prefix}settings WHERE variable='displayFields' FOR UPDATE").rows.dig(0, 0)
      return true if value.nil? || value.empty?
      return false unless value.valid_encoding? && value.bytesize <= 1024 * 1024
      return !value.downcase.include?(col.downcase) if @engine == "smf20"
      fields = JSON.parse(value)
      fields.is_a?(Array) && fields.all? { |field| field.is_a?(Hash) && field["col_name"].is_a?(String) && field["col_name"].downcase != col.downcase }
    rescue JSON::ParserError
      false
    end

    def value_fits?(value)
      @charset ||= @db.query(<<~SQL).rows.dig(0, 0)
        SELECT CHARACTER_SET_NAME FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}themes' AND column_name='value'
      SQL
      case @charset
      when "utf8mb4" then value.bytesize <= 65_535
      when "utf8", "utf8mb3" then value.bytesize <= 65_535 && value.codepoints.all? { |point| point <= 0xffff }
      else
        return false unless @charset&.match?(/\A[a-zA-Z0-9_]+\z/)
        converted = "CONVERT(#{sql_string(value)} USING #{@charset})"
        text, size = @db.query("SELECT CONVERT(#{converted} USING utf8mb4),OCTET_LENGTH(#{converted})").rows.first
        text == value && size <= 65_535
      end
    end

    def sql_string(value) = "CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4)"

    def omitted(row, issue, reason)
      issue.call("profile", row["member"], reason)
      false
    end
  end
end
