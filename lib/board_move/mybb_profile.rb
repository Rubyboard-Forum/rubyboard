require "digest"
require "json"
require "strscan"

module BoardMove
  # MyBB 1.8 stores definition rows separately from each member's dynamic
  # fidN columns. A private package can retain values from any valid column;
  # only an exact, private destination definition permits a write.
  class MybbProfile
    MAX_VALUE_BYTES = 256 * 1024
    MAX_CACHE_BYTES = 16 * 1024 * 1024 - 1
    DEFINITION_FIELDS = %w[fid name description disporder type regex length maxlength required registration
      profile postbit viewableby editableby postnum allowhtml allowmycode allowsmilies allowimgcode allowvideocode].freeze
    DEFINITION_TEXT = %w[name description type regex viewableby editableby].freeze
    RENDER_FLAGS = %w[allowhtml allowmycode allowsmilies allowimgcode allowvideocode].freeze
    TEXT_TYPES = %w[text textarea].freeze
    SINGLE_TYPES = %w[select radio].freeze
    MULTI_TYPES = %w[checkbox multiselect].freeze
    NATIVE_TEXT_TYPES = %w[char varchar tinytext text mediumtext longtext].freeze
    LINK = %r{(?:(?<=[a-z0-9+.-]):\S|//\S|@[\p{L}\p{M}\p{N}-]|(?<=[\p{L}\p{M}\p{N}-])\.[\p{L}\p{M}]|(?:www|ftp)\.\S|\b(?:\d{1,3}\.){3}\d{1,3}\b)}i

    def initialize(db, engine)
      raise Invalid, "Unsupported MyBB profile field engine" unless engine == "mybb18"
      @db, @columns = db, {}
    end

    def read(members:, issue:)
      unless @db.table_names.include?("userfields") && columns("userfields").key?("ufid")
        issue.call("profile", nil, "MyBB custom profile storage unavailable") if @db.table_names.include?("profilefields")
        return
      end
      definitions = if definition_schema?
        @db.query("SELECT #{definition_select} FROM {prefix}profilefields ORDER BY fid").rows.to_h do |values|
          definition = DEFINITION_FIELDS.zip(values).to_h
          [field_key(definition["fid"]), definition]
        end
      else
        issue.call("profile", nil, "MyBB field definitions unavailable; stored custom values retained as private evidence")
        {}
      end
      fields = field_columns
      unknown_columns = columns("userfields").keys - fields - ["ufid"]
      issue.call("profile", nil, "unsupported MyBB userfields columns excluded from custom field move") if unknown_columns.any?
      (definitions.keys - fields).each { |field| issue.call("profile", nil, "#{field || 'MyBB field'} has no native storage column") }
      member_visibility = visibility_available?
      issue.call("profile", nil, "MyBB member group metadata unavailable; personal visibility withheld") unless member_visibility
      cached = cached_definitions(lock: false)
      issue.call("profile", nil, "MyBB field cache unavailable or unsupported; personal visibility withheld") if cached.nil? && fields.any?
      fields.each do |field|
        definition = definitions[field]
        ordinary = definition && valid_definition?(definition)
        supported = ordinary && supported_definition?(definition)
        private_field = ordinary && private_definition?(definition)
        label = ordinary ? definition.fetch("name") : "MyBB #{field} (definition unavailable)"
        digest = fingerprint(ordinary ? definition : { "orphan" => field }, field)
        each_value(field, member_visibility) do |member, value, primary_group, extra_groups, posts|
          unless members.include?(member)
            issue.call("profile", member, "#{field} owner excluded")
            next
          end
          unless valid_value?(value)
            issue.call("profile", member, "#{field} invalid, empty or oversized value omitted")
            next
          end
          literal = supported && literal_value?(definition, value)
          reason = if !ordinary
            "#{field} has no valid MyBB field definition; raw value retained as private evidence"
          elsif !supported
            "#{field} has unsupported type, choices or validation regex; raw value retained as private evidence"
          elsif !private_field
            "#{field} has non-private visibility or rendering settings; raw value retained as private evidence"
          elsif !literal
            "#{field} value requires manual review for literal restore; raw value retained"
          end
          issue.call("profile", member, reason) if reason
          personal = !!(literal && cached && cached[field] == definition && RENDER_FLAGS.all? { |key| definition[key] == 0 } &&
            own_visibility?(definition, primary_group, extra_groups, posts))
          yield({ "field" => field, "label" => label, "member" => member,
            "value" => value, "fingerprint" => digest, "personal" => personal })
        end
      end
    end

    # The caller only invokes this after the operator enables profile restore
    # and maps the member. Never create or modify any field definition.
    def write(row, member:, issue:)
      return omitted(row, issue, "MyBB profile storage unavailable") unless profile_schema?(nil)
      field = row["field"]
      return omitted(row, issue, "invalid MyBB field key or member") unless field_id(field) && member.is_a?(Integer) && member.between?(1, 4_294_967_295)
      return omitted(row, issue, "destination MyBB field column missing") unless field_columns.include?(field)
      values = @db.query("SELECT #{definition_select} FROM {prefix}profilefields WHERE fid=#{field_id(field)}").rows.first
      definition = DEFINITION_FIELDS.zip(values).to_h if values
      unless definition && valid_definition?(definition) && row["label"] == definition["name"] && row["fingerprint"] == fingerprint(definition, field)
        return omitted(row, issue, "destination MyBB field definition does not match exactly")
      end
      return omitted(row, issue, "destination MyBB field is not strictly private plain text") unless private_definition?(definition)
      return omitted(row, issue, "MyBB field type, choices or validation regex unsupported") unless supported_definition?(definition)
      value = row["value"]
      unless valid_value?(value) && literal_value?(definition, value) && fits_column?(fields: columns("userfields"), field: field, value: value)
        return omitted(row, issue, "MyBB value is unsafe, outside field constraints or unrepresentable")
      end
      unless @db.table_names.include?("users") && @db.query("SELECT 1 FROM {prefix}users WHERE uid=#{member} LIMIT 1").rows.any?
        return omitted(row, issue, "destination MyBB member does not exist")
      end
      return omitted(row, issue, "destination MyBB profile cache cannot be checked") unless cache_schema?
      @db.require_transactional!(%w[profilefields userfields datacache])
      locked = @db.query("SELECT #{definition_select} FROM {prefix}profilefields WHERE fid=#{field_id(field)} FOR UPDATE").rows.first
      return omitted(row, issue, "destination MyBB field definition changed") unless locked == values
      cached = cached_definitions(lock: true)
      unless cached && (!cached.key?(field) || cached[field] == definition)
        return omitted(row, issue, "destination MyBB profile cache is stale or unrepresentable")
      end
      existing = @db.query("SELECT `#{field}` FROM {prefix}userfields WHERE ufid=#{member} FOR UPDATE").rows.first
      if existing
        return true if existing.first == value
        return omitted(row, issue, "destination MyBB field already has a value") unless existing.first.nil? || existing.first == ""
        @db.update("userfields", "ufid", member, field => value)
      else
        # Native account migration does not run MyBB's account data handler.
        # Stock userfields has required TEXT columns without defaults, so
        # initialize its existing field columns as MyBB would for a new user.
        blanks = blank_fields
        return omitted(row, issue, "cannot safely initialize destination MyBB userfields row") unless blanks
        @db.insert("userfields", blanks.merge("ufid" => member, field => value))
      end
      true
    end

    private

    def omitted(row, issue, reason)
      issue.call("profile", row["member"], "#{reason}; value omitted")
      false
    end

    def definition_select = DEFINITION_FIELDS.map { |field| "`#{field}`" }.join(",")

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, type, length, bytes, charset, nullable, default|
        SELECT COLUMN_NAME,DATA_TYPE,CHARACTER_MAXIMUM_LENGTH,CHARACTER_OCTET_LENGTH,CHARACTER_SET_NAME,IS_NULLABLE,COLUMN_DEFAULT
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
        [name, { type: type, length: length, bytes: bytes, charset: charset, nullable: nullable, default: default }]
      end
    end

    def profile_schema?(issue)
      tables = @db.table_names
      unless definition_schema? && tables.include?("userfields") && columns("userfields").key?("ufid")
        issue&.call("profile", nil, "MyBB custom profile schema incomplete; values omitted")
        return false
      end
      true
    end

    def definition_schema?
      @db.table_names.include?("profilefields") && (DEFINITION_FIELDS - columns("profilefields").keys).empty?
    end

    def cache_schema?
      @db.table_names.include?("datacache") && %w[title cache].all? { |field| columns("datacache").key?(field) }
    end

    def cached_definitions(lock:)
      return unless cache_schema?
      return @locked_cache if lock && defined?(@locked_cache)
      suffix = lock ? " FOR UPDATE" : ""
      row = @db.query("SELECT cache FROM {prefix}datacache WHERE title='profilefields'#{suffix}").rows.first
      definitions = row ? parse_cache(row.first) : {}
      @locked_cache = definitions if lock
      definitions
    end

    # MyBB's stock cache is a sequential array of definition rows, containing
    # only string keys and scalar string/integer field values. Parse that
    # exact bounded format; never invoke PHP serialization or accept objects,
    # nested custom values, references, duplicate keys or trailing text.
    def parse_cache(text)
      return unless text.is_a?(String) && text.valid_encoding? && text.bytesize <= MAX_CACHE_BYTES
      scanner = StringScanner.new(text.b)
      return unless scanner.scan(/a:(\d{1,4}):\{/)
      count = scanner[1].to_i
      definitions = {}
      count.times do |index|
        return unless scanner.scan(/i:(\d{1,4});/) && scanner[1].to_i == index
        return unless scanner.scan(/a:(\d{1,2}):\{/) && scanner[1].to_i == DEFINITION_FIELDS.size
        definition = {}
        DEFINITION_FIELDS.size.times do
          key = cache_string(scanner)
          return unless DEFINITION_FIELDS.include?(key) && !definition.key?(key)
          if DEFINITION_TEXT.include?(key)
            value = cache_string(scanner)
            return unless value
          elsif scanner.scan(/i:(-?\d{1,10});/)
            value = scanner[1].to_i
          else
            numeric = cache_string(scanner)
            return unless numeric && /\A-?\d{1,10}\z/.match?(numeric)
            value = numeric.to_i
          end
          definition[key] = value
        end
        field = field_key(definition["fid"])
        return unless scanner.scan(/\}/) && field && !definitions.key?(field) && valid_definition?(definition)
        definitions[field] = definition
      end
      definitions if scanner.scan(/\}/) && scanner.eos?
    end

    def cache_string(scanner)
      return unless scanner.scan(/s:(\d{1,7}):"/)
      size = scanner[1].to_i
      return if size > MAX_VALUE_BYTES || scanner.pos + size > scanner.string.bytesize
      value = scanner.string.byteslice(scanner.pos, size).force_encoding(Encoding::UTF_8)
      scanner.pos += size
      value if scanner.scan(/";/) && value.valid_encoding?
    end

    def field_id(field)
      return unless field.is_a?(String) && /\Afid[1-9]\d{0,4}\z/.match?(field)
      number = field.delete_prefix("fid").to_i
      number if number.between?(1, 65_535)
    end

    def field_key(id)
      "fid#{id}" if id.is_a?(Integer) && id.between?(1, 65_535)
    end

    def field_columns
      columns("userfields").keys.select { |field| field_id(field) }
    end

    def valid_definition?(definition)
      label = definition["name"]
      return false unless label.is_a?(String) && label.valid_encoding? && label.length.between?(1, 255) && !label.strip.empty? && !label.match?(/[[:cntrl:]]/)
      DEFINITION_FIELDS.all? do |field|
        value = definition[field]
        if DEFINITION_TEXT.include?(field)
          value.is_a?(String) && value.valid_encoding? && value.bytesize <= MAX_VALUE_BYTES && !value.include?("\0")
        else
          value.is_a?(Integer)
        end
      end
    end

    def fingerprint(definition, field)
      Digest::SHA256.hexdigest(JSON.generate({ "engine" => "mybb18", "field" => field, "definition" => definition }))
    end

    def private_definition?(definition)
      definition["viewableby"] == "" && %w[profile postbit].all? { |key| definition[key] == 0 } &&
        RENDER_FLAGS.all? { |key| definition[key] == 0 }
    end

    def kind_and_choices(definition)
      kind, option_text = definition.fetch("type").split("\n", 2)
      if TEXT_TYPES.include?(kind)
        return [kind, []] if option_text.nil?
      elsif SINGLE_TYPES.include?(kind) || MULTI_TYPES.include?(kind)
        choices = option_text.to_s.split("\n", -1).map(&:strip)
        return [kind, choices] if choices.any? && choices.none?(&:empty?) && choices.uniq == choices
      end
      [nil, []]
    end

    def supported_definition?(definition)
      kind, = kind_and_choices(definition)
      kind && definition.fetch("regex") == "" && definition["maxlength"].is_a?(Integer) && definition["maxlength"].between?(0, 65_535)
    end

    def valid_value?(value)
      value.is_a?(String) && value.valid_encoding? && !value.empty? && value.bytesize <= MAX_VALUE_BYTES && !value.include?("\0")
    end

    def literal_value?(definition, value)
      kind, choices = kind_and_choices(definition)
      return false if value.delete("\n\t").match?(/\p{C}/) || value.match?(/[<>\[\]]|&[A-Za-z0-9#]|(?:\A|\n)[ \t]*\/(?:me|slap)[ \t]/i) || value.match?(LINK)
      if TEXT_TYPES.include?(kind)
        return false if kind == "text" && value.match?(/[\n\t]/)
        maximum = definition.fetch("maxlength")
        maximum.zero? || value.length <= maximum
      elsif SINGLE_TYPES.include?(kind)
        choices.include?(value)
      else
        selected = value.split("\n", -1)
        selected.uniq == selected && selected.all? { |choice| choices.include?(choice) }
      end
    end

    def visibility_available?
      @db.table_names.include?("users") && %w[uid usergroup additionalgroups postnum].all? { |field| columns("users").key?(field) }
    end

    def each_value(field, visibility)
      membership = visibility ? "u.usergroup,u.additionalgroups,u.postnum" : "NULL,NULL,NULL"
      join = visibility ? "LEFT JOIN {prefix}users u ON u.uid=f.ufid" : ""
      last = nil
      loop do
        after = last ? "AND f.ufid>#{last}" : ""
        rows = @db.query("SELECT f.ufid,f.`#{field}`,#{membership} FROM {prefix}userfields f #{join} WHERE OCTET_LENGTH(f.`#{field}`)>0 #{after} ORDER BY f.ufid LIMIT 100").rows
        rows.each { |row| yield(*row) }
        break if rows.size < 100
        last = rows.last.first
      end
    end

    def own_visibility?(definition, primary, extra, posts)
      minimum = definition["postnum"]
      return false unless primary.is_a?(Integer) && primary.positive? && posts.is_a?(Integer) && minimum.is_a?(Integer) && minimum.between?(0, posts)
      editable = definition["editableby"]
      return true if editable == "-1"
      return false unless editable.is_a?(String) && /\A[1-9]\d*(?:,[1-9]\d*)*\z/.match?(editable)
      allowed = editable.split(",").map(&:to_i)
      return true if allowed.include?(primary)
      return false unless extra.is_a?(String) && (extra.empty? || /\A[1-9]\d*(?:,[1-9]\d*)*\z/.match?(extra))
      (allowed & extra.split(",").map(&:to_i)).any?
    end

    def blank_fields
      shape = columns("userfields")
      return unless shape.all? do |field, data|
        field == "ufid" || (field_id(field) ? NATIVE_TEXT_TYPES.include?(data[:type]) : data[:nullable] == "YES" || !data[:default].nil?)
      end
      field_columns.to_h { |field| [field, ""] }
    end

    def fits_column?(fields:, field:, value:)
      column = fields[field]
      return false unless column && NATIVE_TEXT_TYPES.include?(column[:type])
      length, bytes, charset = column.values_at(:length, :bytes, :charset)
      return false unless length && bytes && charset && value.length <= length.to_i
      byte_limit = bytes.to_i
      return value.bytesize <= byte_limit if charset == "utf8mb4"
      return value.bytesize <= byte_limit && value.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset.match?(/\A[a-zA-Z0-9_]+\z/)

      hex = value.unpack1("H*")
      encoded_size, converted = @db.query("SELECT OCTET_LENGTH(CONVERT(CONVERT(X'#{hex}' USING utf8mb4) USING #{charset})), CONVERT(CONVERT(CONVERT(X'#{hex}' USING utf8mb4) USING #{charset}) USING utf8mb4)").rows.first
      converted == value && encoded_size <= byte_limit
    end
  end
end
