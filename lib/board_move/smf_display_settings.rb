require "pathname"

module BoardMove
  # SMF 2.0 stores an offset from the board's displayed time. SMF 2.1
  # stores an IANA zone, and keeps the older relative offset for compatibility.
  class SmfDisplaySettings
    FIELDS = %w[time_offset time_format lngfile].freeze
    ZONE = /\A[A-Za-z0-9_+-]+(?:\/[A-Za-z0-9_+-]+)*\z/
    SLUG = /\A[A-Za-z][A-Za-z0-9_+-]{0,79}\z/
    UTC_ZONES = %w[UTC Etc/UTC GMT Etc/GMT GMT0 Etc/GMT0 Etc/GMT+0 Etc/GMT-0 UCT Etc/UCT Universal Etc/Universal Zulu Etc/Zulu Greenwich Etc/Greenwich].freeze
    FORMATS = /%[aAedjuwUVWbBhmCgGyYHkIlMpPrRSTXzZcDFsx%]/
    LANGUAGE_PACKS = {
      "en" => %w[english english-utf8],
      "en-GB" => %w[english_british english_british-utf8 english_uk english_uk-utf8 english_gb english_gb-utf8 british_english british_english-utf8],
      "es-ES" => %w[spanish_es spanish_es-utf8]
    }.freeze

    def initialize(db, engine)
      raise BoardTransfer::Invalid, "Expected SMF 2.0 or 2.1" unless %w[smf20 smf21].include?(engine)
      @db, @engine = db, engine
      root = ENV["MEDIA_ROOT"]
      @root = Pathname.new(root) unless root.nil? || root.empty?
      @zones = {}
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      selected = (modern? ? FIELDS + ["timezone"] : FIELDS) & columns.keys
      return if selected.empty? || !columns.key?("id_member")
      names = selected.map do |name|
        if name == "time_offset"
          name
        else
          maximum = name == "time_format" ? 128 : 80
          "CASE WHEN OCTET_LENGTH(#{name})<=#{maximum} THEN #{name} END"
        end
      end.join(",")
      members.each_slice(250) do |batch|
        ids = batch.select { |id| member_id?(id) }
        next if ids.empty?
        @db.query("SELECT id_member,#{names} FROM {prefix}members WHERE id_member IN (#{ids.join(',')}) ORDER BY id_member").rows.each do |member, *values|
          native = selected.zip(values).to_h
          fields = {}
          warn = ->(reason) { issue.call("display", member, reason) }
          read_clock(native, fields, warn)
          if native.key?("lngfile")
            language = native["lngfile"]
            if language == "" || slug?(language)
              fields["language"] = language
              locale = locale_for(language)
              fields["locale"] = locale if locale
            else
              warn.call("Invalid SMF language omitted")
            end
          end
          if native.key?("time_format")
            format = native["time_format"]
            if time_format?(format)
              fields["time_format"] = format
            else
              warn.call("Unsupported SMF time format omitted")
            end
          end
          yield member, fields.merge("engine" => @engine) unless fields.empty?
        end
      end
    end

    # NativeTarget owns the transaction and supplies a newly allocated ID.
    # Incoming settings never provide SQL identifiers or other account data.
    def write(member:, fields:, issue:)
      raise BoardTransfer::Invalid, "Invalid destination member" unless member_id?(member)
      updates = {}
      warn = ->(reason) { issue.call("display", member, reason) }
      if fields.keys.intersect?(%w[zone offset relative_offset])
        clock = modern? ? modern_values(fields, warn) : legacy_values(fields, warn)
        if clock
          updates.merge!(clock)
        else
          warn.call("SMF cannot represent this time zone or board-relative offset exactly")
        end
      end
      if fields.key?("language") || fields.key?("locale")
        language = language_for(fields)
        if language && fits?("lngfile", language)
          updates["lngfile"] = language
          if smf_source?(fields) && !fields["language"].to_s.empty? && fields["language"] != language
            warn.call("Original SMF language slug cannot be used; installed matching locale selected")
          end
        elsif fields["language"] != "" && settings["userLanguage"] != "1"
          warn.call("Native SMF member language selection unavailable")
        else
          warn.call("Matching SMF language pack unavailable")
        end
      end
      if fields.key?("time_format") || fields.key?("date_format")
        format = fields["time_format"]
        format_engine = fields.fetch("format_engine", fields["engine"])
        native = %w[smf20 smf21].include?(format_engine)
        if (native || format == "") && time_format?(format) && fits?("time_format", format) && fields["date_format"].to_s.empty?
          updates["time_format"] = format
          if native && format_engine != @engine && format.match?(/%[cxX]/)
            warn.call("Locale-dependent SMF date directives may display differently across branches")
          end
        elsif fields["date_format"] == "" && format.nil? && fits?("time_format", "")
          updates["time_format"] = ""
        else
          warn.call("SMF combined date and time format unavailable")
        end
      end
      return if updates.empty?
      return warn.call("SMF display settings storage unavailable") unless columns.key?("id_member")
      @transactional ||= @db.require_transactional!(%w[members])
      @db.update("members", "id_member", member, updates)
    end

    private

    def modern? = @engine == "smf21"
    def smf_source?(fields) = %w[smf20 smf21].include?(fields.fetch("language_engine", fields["engine"]))
    def member_id?(id) = id.is_a?(Integer) && id.between?(1, 2**32 - 1)
    def slug?(name) = name.is_a?(String) && name.ascii_only? && SLUG.match?(name)
    def offset?(value) = value.is_a?(Integer) && value.between?(-840, 840)
    def relative?(value) = value.is_a?(Integer) && value.between?(-1410, 1410)

    def columns
      @columns ||= @db.query(<<~SQL).rows.filter_map do |name, type, length|
        SELECT column_name,data_type,character_maximum_length FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}members'
      SQL
        if name == "id_member" && %w[tinyint smallint mediumint int bigint].include?(type)
          [name, nil]
        elsif name == "time_offset" && %w[float double].include?(type)
          [name, nil]
        elsif %w[lngfile time_format timezone].include?(name) && %w[char varchar tinytext text].include?(type)
          [name, length]
        end
      end.to_h
    end

    def fits?(column, value)
      columns.key?(column) && (!columns[column] || value.length <= columns[column])
    end

    def has_columns?(table, required)
      return false unless @db.table_names.include?(table)
      available = @db.query("SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.flatten
      (required - available).empty?
    end

    def settings
      @settings ||= if has_columns?("settings", %w[variable value])
        @db.query("SELECT variable,value FROM {prefix}settings WHERE variable IN ('default_timezone','time_offset','userLanguage')").rows.to_h
      else
        {}
      end
    end

    # A missing installer/PHP timezone is unknown, even on a UTC lab host.
    # SMF 2.1 validates the *site* zone against the ordinary PHP zone list,
    # which excludes compatibility aliases. User zones can use those aliases.
    def site_clock
      @site_clock ||= begin
        raw_zone = settings["default_timezone"]
        zone = raw_zone if zone?(raw_zone) && (!modern? || canonical_site_zone?(raw_zone))
        offset = hour_minutes(settings["time_offset"], 1440) unless modern?
        { zone: zone, offset: offset }
      end
    end

    def canonical_site_zone?(zone)
      return true if zone == "UTC"
      @site_zones ||= File.readlines("/usr/share/zoneinfo/zone.tab", chomp: true).filter_map { |line| line.split("\t")[2] unless line.start_with?("#") }
      @site_zones.include?(zone)
    rescue SystemCallError
      false
    end

    def zone?(name)
      return false unless name.is_a?(String) && name.ascii_only? && name.bytesize <= 80 && ZONE.match?(name)
      return false if %w[posix right localtime posixrules Factory].include?(name.split("/").first)
      @zones.fetch(name) do
        root = Pathname.new("/usr/share/zoneinfo").realpath
        path = root.join(name).realpath
        @zones[name] = path.to_s.start_with?(root.to_s + "/") && path.file? && File.binread(path, 4) == "TZif"
      rescue SystemCallError
        @zones[name] = false
      end
    end

    # Only the explicit UTC/fixed GMT zones have a known constant offset at
    # all dates. A city with the same offset today is not a fixed-time zone.
    def fixed_offset(zone)
      return 0 if UTC_ZONES.include?(zone)
      match = /\AEtc\/GMT([+-])([1-9]|1[0-4])\z/.match(zone.to_s)
      return unless match
      match[2].to_i * 60 * (match[1] == "+" ? -1 : 1)
    end

    def fixed_zone(minutes)
      return "UTC" if minutes.zero?
      return unless offset?(minutes) && (minutes % 60).zero?
      zone = "Etc/GMT#{minutes.negative? ? '+' : '-'}#{minutes.abs / 60}"
      zone if zone?(zone)
    end

    # SMF stores FLOAT hours. Allow only the tiny representation error of
    # a minute-aligned value (including fractional-hour offsets).
    def hour_minutes(value, bound)
      text = value.to_s
      return unless /\A[+-]?\d+(?:\.\d+)?(?:e[+-]?\d+)?\z/i.match?(text)
      minutes = Float(text) * 60
      return unless minutes.finite?
      nearest = minutes.round
      nearest if nearest.between?(-bound, bound) && (minutes - nearest).abs <= 0.001
    rescue ArgumentError, RangeError
      nil
    end

    def hours(minutes) = format("%.8f", minutes / 60.0)

    def read_clock(native, fields, warn)
      return unless native.key?("time_offset") || native.key?("timezone")
      relative = hour_minutes(native["time_offset"], 1410) if native.key?("time_offset")
      warn.call("Unsupported SMF relative time offset omitted") if native.key?("time_offset") && relative.nil?
      site = site_clock
      if relative
        fields["relative_offset"] = relative
        fields["site_zone"] = site[:zone] if site[:zone]
        fields["site_offset"] = site[:offset] unless site[:offset].nil?
      end
      if modern?
        zone = native["timezone"]
        if zone?(zone)
          read_zone(zone, fields)
        elsif zone == "" && (relative == 0 || !native.key?("time_offset")) && site[:zone]
          fields["site_zone"] = site[:zone]
          fields["zone_inherited"] = true
          read_zone(site[:zone], fields)
        elsif zone == "" || !native.key?("timezone")
          warn.call("SMF legacy time offset requires a verified named zone; original relative offset retained")
        else
          warn.call("Unsupported SMF member time zone omitted")
        end
      elsif relative
        if site[:zone] && site[:offset]
          shift = site[:offset] + relative
          base = fixed_offset(site[:zone])
          if base && offset?(base + shift)
            fields["offset"] = base + shift
            fields["dst"] = 0
            fields["zone"] = "UTC" if fields["offset"].zero?
            fields["zone_inherited"] = true if fields["zone"] && relative.zero? && site[:offset].zero?
          elsif shift.zero?
            read_zone(site[:zone], fields)
            fields["zone_inherited"] = true if relative.zero? && site[:offset].zero?
          else
            warn.call("SMF board-relative offset has no exact standalone UTC time zone")
          end
        else
          warn.call("SMF board time anchor unavailable; original relative offset retained")
        end
      end
    end

    def read_zone(zone, fields)
      fields["zone"] = zone
      fixed = fixed_offset(zone)
      fields["dst"] = fixed ? 0 : 2
      fields["offset"] = fixed if fixed && offset?(fixed)
    end

    # Return either an exact named zone or an exact fixed display offset.
    # Forced daylight time can be carried as a constant +60 minute shift;
    # automatic daylight without a city cannot be carried across engines.
    def requested_clock(fields, warn)
      zone = fields["zone"]
      offset = fields["offset"]
      mode = fields["dst"]
      return unless mode.nil? || [0, 1, 2].include?(mode)
      if zone
        return unless zone?(zone)
        base = fixed_offset(zone)
        return if offset && (!base || base != offset)
        if base
          return if mode == 2
          if mode == 1
            warn.call("SMF stores the fixed daylight adjustment without a separate daylight switch")
            return { offset: base + 60 } if offset?(base + 60)
            return
          end
        elsif mode && mode != 2
          return
        end
        { zone: zone, offset: base }
      elsif offset?(offset) && [nil, 0, 1].include?(mode)
        effective = offset + (mode == 1 ? 60 : 0)
        return unless offset?(effective)
        warn.call("SMF stores the fixed daylight adjustment without a separate daylight switch") if mode == 1
        { offset: effective }
      end
    end

    def legacy_values(fields, warn)
      return unless columns.key?("time_offset")
      site = site_clock
      clock = requested_clock(fields, warn)
      if clock && site[:zone] && site[:offset]
        base = fixed_offset(site[:zone])
        relative = if !clock[:offset].nil? && base
          clock[:offset] - base - site[:offset]
        elsif clock[:zone] == site[:zone]
          -site[:offset]
        end
        return { "time_offset" => hours(relative) } if relative?(relative)
      end
      # A variable site zone plus a nonzero offset cannot be named exactly.
      # Only replay the original relation on a confirmed matching board.
      if fields.fetch("clock_engine", fields["engine"]) == "smf20" && relative?(fields["relative_offset"]) && site[:zone] && site[:offset] &&
          fields["site_zone"] == site[:zone] && fields["site_offset"] == site[:offset] && !fields.key?("zone") && !fields.key?("offset")
        return { "time_offset" => hours(fields["relative_offset"]) }
      end
      nil
    end

    def modern_values(fields, warn)
      clock = requested_clock(fields, warn)
      site = site_clock
      smf_clock = fields.fetch("clock_engine", fields["engine"]) == "smf21"
      matching_site = smf_clock && site[:zone] && fields["site_zone"] == site[:zone]
      if clock
        zone = clock[:zone] || fixed_zone(clock[:offset])
        return unless zone && fits?("timezone", zone)
        zone = "" if fields["zone_inherited"] && clock[:zone] && clock[:zone] == site[:zone] && [nil, 0].include?(fields["relative_offset"])
        updates = { "timezone" => zone }
        if relative?(fields["relative_offset"]) && smf_clock
          if matching_site && columns.key?("time_offset")
            updates["time_offset"] = hours(fields["relative_offset"])
          elsif fields["relative_offset"] != 0
            warn.call("SMF legacy relative offset omitted because the board time anchor differs")
          end
        end
        return updates
      end
      # Retain SMF 2.1's old blank-zone behavior only on the same known site
      # zone. Its native heuristic must not be used to guess a new location.
      if matching_site && relative?(fields["relative_offset"]) && !fields.key?("zone") && !fields.key?("offset") &&
          fits?("timezone", "") && columns.key?("time_offset")
        return { "timezone" => "", "time_offset" => hours(fields["relative_offset"]) }
      end
      nil
    end

    def time_format?(value)
      return false unless value.is_a?(String) && value.valid_encoding? && value.bytesize <= 128 && value.length <= 80
      return true if value.empty?
      return false if value.match?(/[<>"'&\p{C}\u2028\u2029\u{10000}-\u{10ffff}]/u)
      value.match?(FORMATS) && !value.gsub(FORMATS, "").include?("%")
    end

    def locale_for(language)
      return if language == ""
      return installed_packs[language] if installed_packs.key?(language)
      LANGUAGE_PACKS.find { |_, slugs| slugs.include?(language) }&.first
    end

    def language_for(fields)
      raw = fields["language"]
      return "" if raw == ""
      return unless settings["userLanguage"] == "1"
      locale = fields["locale"]
      if smf_source?(fields) && slug?(raw) && installed_packs.key?(raw)
        return raw if !locale || installed_packs[raw] == locale
      end
      return unless locale
      candidates = installed_packs.select { |_, mapped| mapped == locale }.keys
      return if candidates.empty?
      # The native 2.0 selector prefers the -utf8 variant if both exist.
      candidates.sort_by { |slug| [!modern? && slug.end_with?("-utf8") ? 0 : 1, LANGUAGE_PACKS.fetch(locale, []).index(slug) || 100, slug] }.first
    end

    def installed_packs
      @installed_packs ||= begin
        directory = languages_directory
        files = directory ? directory.children.sort : []
        files.filter_map do |file|
          match = /\Aindex\.([A-Za-z][A-Za-z0-9_+-]{0,79})\.php\z/.match(file.basename.to_s)
          next unless match && (!modern? || !match[1].end_with?("-utf8")) && file.file? && file.realpath == file
          slug = match[1]
          contents = File.binread(file, 16 * 1024)
          declared = contents.match(/\$txt\[['"]lang_locale['"]\]\s*=\s*['"]([^'"\r\n]+)['"]\s*;/n)&.[](1)
          locale = if declared
            { "en_us" => "en", "en_gb" => "en-GB", "es_es" => "es-ES" }[declared.split(".", 2).first.tr("-", "_").downcase]
          else
            LANGUAGE_PACKS.find { |_, slugs| slugs.include?(slug) }&.first
          end
          [slug, locale]
        rescue SystemCallError
          nil
        end.to_h
      end
    rescue SystemCallError
      @installed_packs = {}
    end

    # Use only the default-theme packs present on the stopped clone, never
    # a stale path outside it or PHP code executed from a language file.
    def languages_directory
      return unless @root&.absolute? && @root.directory? && @root.realpath == @root && has_columns?("themes", %w[id_theme id_member variable value])
      path = @db.query("SELECT value FROM {prefix}themes WHERE id_theme=1 AND id_member=0 AND variable='theme_dir'").rows.dig(0, 0)
      return unless path
      directory = Pathname.new(path).join("languages")
      directory if directory.absolute? && directory.to_s.start_with?(@root.to_s + "/") && directory.directory? && directory.realpath == directory
    rescue SystemCallError, ArgumentError
      nil
    end
  end
end
