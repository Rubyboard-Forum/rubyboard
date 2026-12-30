require "bigdecimal"
require "pathname"
require "set"

module BoardMove
  # In 3.0 the offset is stored in hours and the separate DST switch adds an
  # hour regardless of season. From 3.1 phpBB uses PHP DateTimeZone instead.
  # A named zone must never be guessed from an offset and DST switch.
  class PhpbbDisplaySettings
    ENGINES = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    COLUMNS = %w[user_timezone user_dst user_lang user_dateformat].freeze
    LANGUAGES = {
      "en" => "en-GB", "en_us" => "en", "en-us" => "en",
      "es" => "es-ES", "es_x_tu" => "es-ES", "es-x-tu" => "es-ES"
    }.freeze
    LOCALE_PACKS = { "en" => %w[en_us en-us en], "en-GB" => %w[en], "es-ES" => %w[es es_x_tu es-x-tu] }.freeze

    def initialize(db, engine)
      raise Invalid, "Unsupported phpBB display settings profile" unless ENGINES.include?(engine)
      @db, @engine, @columns = db, engine, {}
      @root = Pathname.new(ENV["MEDIA_ROOT"]) if ENV["MEDIA_ROOT"]
      @language_files = {}
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      return unless columns("users").key?("user_id")
      fields = COLUMNS & columns("users").keys
      fields.delete("user_dst") unless legacy?
      return if fields.empty?

      installed = installed_languages
      restriction = columns("users").key?("user_type") ? " AND user_type<>2" : ""
      selection = fields.map do |field|
        field == "user_dst" || (legacy? && field == "user_timezone") ? field : "CASE WHEN OCTET_LENGTH(#{field})<=128 THEN #{field} END"
      end.join(",")
      members.select { |member| member_id?(member) }.sort.each_slice(250) do |ids|
        @db.query("SELECT user_id,#{selection} FROM {prefix}users WHERE user_id IN (#{ids.join(',')})#{restriction} ORDER BY user_id").rows.each do |id, *values|
          native = fields.zip(values).to_h
          settings = { "engine" => @engine }
          if native.key?("user_timezone")
            timezone = source_timezone(native)
            if timezone
              settings.merge!(timezone)
            elsif native["user_timezone"] != ""
              issue.call("display", id, "source timezone or daylight setting unavailable or unsupported")
            end
          end
          if native.key?("user_lang")
            language = native["user_lang"]
            if language == "" || language_slug?(language)
              settings["language"] = language
              if installed.include?(language)
                locale = LANGUAGES[language]
                settings["locale"] = locale if locale
              elsif language != ""
                issue.call("display", id, "source language pack cannot be verified; raw preference retained")
              end
            else
              issue.call("display", id, "source language preference unsupported")
            end
          end
          if native.key?("user_dateformat")
            if date_format?(native["user_dateformat"])
              settings["date_format"] = native["user_dateformat"]
            else
              issue.call("display", id, "source date and time format unsupported")
            end
          end
          yield id, settings if settings.size > 1
        end
      end
    end

    # The caller supplies the new account ID after identity mapping. Updates
    # are limited to the four native display columns and never touch contact,
    # authentication, role, online presence or messaging settings.
    def write(member:, fields:, issue:)
      return omitted(issue, member, "destination member unavailable") unless member_id?(member) && columns("users").key?("user_id")
      changes = {}
      if fields.keys.intersect?(%w[zone zone_label zone_inherited offset dst dst_active relative_offset site_zone site_offset])
        timezone = target_timezone(fields)
        if timezone && timezone.all? { |column, value| representable?(column, value) }
          changes.merge!(timezone)
        else
          issue.call("display", member, "timezone or daylight preference unavailable in destination profile")
        end
      end
      if fields.key?("language") || fields.key?("locale")
        language = target_language(fields)
        if language && representable?("user_lang", language)
          changes["user_lang"] = language
        else
          issue.call("display", member, "matching destination language pack unavailable")
        end
      end
      if fields.key?("date_format")
        date_format = fields["date_format"]
        if ENGINES.include?(fields.fetch("format_engine", fields["engine"])) && date_format?(date_format) && representable?("user_dateformat", date_format)
          changes["user_dateformat"] = date_format
        else
          issue.call("display", member, "native date and time format cannot be represented")
        end
      end
      if fields.key?("time_format")
        issue.call("display", member, "phpBB uses a combined date and time format; separate time preference omitted")
      end
      return false if changes.empty?

      unless @transactional
        @db.require_transactional!(["users"])
        @transactional = true
      end
      restriction = columns("users").key?("user_type") ? " AND user_type<>2" : ""
      rows = @db.query("SELECT user_id FROM {prefix}users WHERE user_id=#{member}#{restriction} FOR UPDATE").rows
      return omitted(issue, member, "destination member unavailable") unless rows == [[member]]
      @db.update("users", "user_id", member, changes)
      true
    end

    private

    def legacy? = @engine == "phpbb30"
    def member_id?(member) = member.is_a?(Integer) && member > 1
    def offset?(value) = value.is_a?(Integer) && value.between?(-840, 840)
    def language_slug?(value) = value.is_a?(String) && value.ascii_only? && /\A[A-Za-z][A-Za-z0-9_-]{0,29}\z/.match?(value)

    def omitted(issue, member, reason)
      issue.call("display", member, reason)
      false
    end

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, type, length, scale, precision|
        SELECT COLUMN_NAME,DATA_TYPE,CHARACTER_MAXIMUM_LENGTH,NUMERIC_SCALE,NUMERIC_PRECISION
        FROM information_schema.columns WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='{prefix}#{table}'
      SQL
        [name, { type: type, length: length, scale: scale, precision: precision }]
      end
    end

    def installed_languages
      @installed_languages ||= begin
        if columns("lang").key?("lang_iso")
          restriction = columns("lang").key?("lang_id") ? " AND lang_id>0" : ""
          rows = @db.query("SELECT lang_iso FROM {prefix}lang WHERE OCTET_LENGTH(lang_iso)<=30#{restriction}").rows
          Set.new(rows.flatten.select { |slug| language_slug?(slug) })
        else
          Set.new
        end
      end
    end

    def representable?(column, value)
      definition = columns("users")[column]
      return false unless definition
      if column == "user_timezone" && legacy?
        definition[:type] == "decimal" && definition[:scale] >= 2 &&
          Rational(value).abs < 10**(definition[:precision] - definition[:scale])
      elsif column == "user_dst"
        %w[tinyint smallint mediumint int bigint].include?(definition[:type])
      else
        %w[char varchar].include?(definition[:type]) && value.length <= definition[:length]
      end
    end

    def date_format?(value)
      return false unless value.is_a?(String) && value.bytesize.between?(1, 128)
      value = value.dup.force_encoding(Encoding::UTF_8)
      return false unless value.valid_encoding?
      # Native date templates are rendered in HTML and may contain literal
      # text. Reject markup/attribute delimiters, controls and astral text
      # unrepresentable in the older engines' utf8mb3 date columns.
      !value.match?(/[<>"&\p{C}\u{10000}-\u{10ffff}]/u) && [0, 2].include?(value.count("|"))
    end

    def source_timezone(native)
      raw = native["user_timezone"]
      if legacy?
        text = raw.is_a?(BigDecimal) ? raw.to_s("F") : raw.to_s
        return unless /\A-?\d+(?:\.\d+)?\z/.match?(text)
        minutes = Rational(text) * 60
        dst = native["user_dst"]
        return unless minutes.denominator == 1 && offset?(minutes.to_i) && [0, 1].include?(dst)
        { "offset" => minutes.to_i, "dst" => dst }
      elsif known_zone?(raw)
        { "zone" => raw, "dst" => raw == "UTC" ? 0 : 2 }
      elsif (minutes = fixed_offset(raw))
        { "offset" => minutes, "dst" => 0 }
      end
    end

    def fixed_offset(value)
      return unless value.is_a?(String) && value.ascii_only?
      match = /\A([+-])(\d{2}):([0-5]\d)\z/.match(value)
      return unless match
      minutes = (match[2].to_i * 60 + match[3].to_i) * (match[1] == "-" ? -1 : 1)
      minutes if offset?(minutes)
    end

    def known_zone?(value)
      return false unless value.is_a?(String) && value.ascii_only? && value.length <= 100
      return true if value == "UTC"
      return false unless /\A[A-Za-z0-9_+-]+(?:\/[A-Za-z0-9_+-]+)+\z/.match?(value)
      zone_names.include?(value)
    end

    def zone_names
      @zone_names ||= begin
        names = Set.new
        # Zone and Link entries are native tzdb identifiers. The zone table
        # fallback excludes deprecated aliases if the OS ships only tab files.
        if File.file?("/usr/share/zoneinfo/tzdata.zi")
          File.foreach("/usr/share/zoneinfo/tzdata.zi") do |line|
            kind, target, name = line.split(" ", 4)
            names.add(target) if kind == "Z" || kind == "Zone"
            names.add(name) if kind == "L" || kind == "Link"
          end
        else
          %w[zone.tab zone1970.tab].each do |file|
            path = "/usr/share/zoneinfo/#{file}"
            next unless File.file?(path)
            File.foreach(path) { |line| names.add(line.split("\t")[2]&.strip) unless line.start_with?("#") }
          end
        end
        names
      rescue SystemCallError
        Set.new
      end
    end

    def target_timezone(fields)
      zone, offset, dst = fields.values_at("zone", "offset", "dst")
      if legacy?
        if zone == "UTC" && (offset.nil? || offset == 0) && (dst.nil? || dst == 0)
          offset, dst = 0, 0
        elsif !zone.nil?
          return
        end
        return unless offset?(offset) && [0, 1].include?(dst) && (offset % 3).zero?
        # DECIMAL(5,2) stores exact whole minutes only where 100*offset/60
        # is integral. Pass a decimal string to Database's literal writer.
        { "user_timezone" => format("%.2f", Rational(offset, 60)), "user_dst" => dst }
      elsif zone
        return unless known_zone?(zone) && (dst.nil? || dst == 2 || (zone == "UTC" && dst == 0))
        return unless offset.nil? || (zone == "UTC" && offset == 0)
        { "user_timezone" => zone }
      elsif offset?(offset) && dst == 0
        # Stock modern phpBB's validator also accepts PHP fixed offsets and
        # preserves their exact minute values without automatic summer time.
        text = format("%s%02d:%02d", offset.negative? ? "-" : "+", offset.abs / 60, offset.abs % 60)
        { "user_timezone" => text }
      end
    end

    def target_language(fields)
      raw, locale = fields.values_at("language", "locale")
      installed = installed_languages
      if ENGINES.include?(fields.fetch("language_engine", fields["engine"])) && !raw.nil?
        return "" if raw == ""
        return raw if language_slug?(raw) && installed.include?(raw) && language_file?(raw)
        return nil
      end
      # A canonical preference from a different engine can only select a
      # known matching installed phpBB language pack.
      return "" if raw == "" && locale.nil?
      LOCALE_PACKS.fetch(locale, []).find { |slug| installed.include?(slug) && language_file?(slug) }
    end

    # The registry is phpBB's UCP installation check. When a full local
    # clone is available, also check the common language file phpBB loads.
    def language_file?(slug)
      return true unless @root
      @language_files.fetch(slug) do
        file = @root.join("language", slug, "common.php")
        @language_files[slug] = @root.absolute? && file.realpath == file && file.file? && file.readable?
      rescue SystemCallError
        @language_files[slug] = false
      end
    end
  end
end
