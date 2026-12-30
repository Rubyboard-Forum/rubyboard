require "pathname"

module BoardMove
  # MyBB 1.8 keeps the numeric base offset, the user's DST choice and
  # the currently applied daylight hour separately. None names a city.
  class MybbDisplaySettings
    COLUMNS = %w[timezone dstcorrection dst language dateformat timeformat].freeze
    # inc/init.php indexes the selector values from 1. Blank and 0 inherit.
    FORMATS = {
      "date_format" => ["", "m-d-Y", "m-d-y", "m.d.Y", "m.d.y", "d-m-Y", "d-m-y", "d.m.Y", "d.m.y",
        "F jS, Y", "l, F jS, Y", "jS F, Y", "l, jS F, Y", "Y-m-d"],
      "time_format" => ["", "h:i a", "h:i A", "H:i"]
    }.freeze
    # inc/functions.php get_supported_timezones(). Do not round a value to
    # the nearest selector entry, including unusual quarter-hour offsets.
    HOURS = ((-12..14).map(&:to_s) + %w[-9.5 -4.5 -3.5 3.5 4.5 5.5 5.75 6.5 8.5 8.75 9.5 10.5 11.5 12.75]).freeze
    OFFSETS = HOURS.to_h { |hours| [hours, (Rational(hours) * 60).to_i] }.freeze
    PACKS = {
      "en" => %w[english en en_US en_us],
      "en-GB" => %w[english_uk english_gb british_english en_GB en_gb en-GB],
      "es-ES" => %w[espanol spanish spanish_es es_ES es_es es-ES es]
    }.freeze
    SLUG = /\A[a-zA-Z][a-zA-Z0-9_-]{0,49}\z/

    def initialize(db, engine)
      raise BoardTransfer::Invalid, "Expected MyBB 1.8" unless engine == "mybb18"
      @db = db
      @root = Pathname.new(ENV["MEDIA_ROOT"]) if ENV["MEDIA_ROOT"]
      @packs = {}
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      selected = COLUMNS & columns.keys
      return if selected.empty? || !columns.key?("uid")

      names = selected.map { |name| "CASE WHEN OCTET_LENGTH(#{name})<=50 THEN #{name} END" }.join(",")
      members.each_slice(250) do |batch|
        ids = batch.select { |id| member_id?(id) }
        next if ids.empty?

        rows = @db.query("SELECT uid,#{names} FROM {prefix}users WHERE uid IN (#{ids.join(',')}) ORDER BY uid").rows
        rows.each do |member, *values|
          native = selected.zip(values).to_h
          fields = {}
          warn = ->(reason) { issue.call("display", member, reason) }
          read_clock(native, fields, warn) if native.key?("timezone")
          if native.key?("language")
            language = native["language"]
            if language == "" || slug?(language)
              fields["language"] = language
              if language != "" && installed?(language)
                locale = PACKS.find { |_, names| names.include?(language) }&.first
                fields["locale"] = locale if locale
              elsif language != ""
                warn.call("MyBB language pack unavailable. Raw preference retained")
              end
            else
              warn.call("Invalid MyBB language omitted")
            end
          end
          FORMATS.each do |key, choices|
            column = key.delete("_")
            next unless native.key?(column)
            index = native[column]
            index = "0" if index == ""
            if /\A(?:0|[1-9]\d?)\z/.match?(index.to_s) && choices[index.to_i]
              fields[key] = choices.fetch(index.to_i)
            else
              warn.call("Unsupported MyBB #{key.tr('_', ' ')} omitted")
            end
          end
          yield member, fields.merge("engine" => "mybb18") unless fields.empty?
        end
      end
    end

    # NativeTarget owns the transaction and supplies a newly allocated uid.
    # Never use the incoming keys directly as database column names.
    def write(member:, fields:, issue:)
      raise BoardTransfer::Invalid, "Invalid destination member" unless member_id?(member)
      updates = {}
      warn = ->(reason) { issue.call("display", member, reason) }
      if fields.key?("offset") || fields.key?("zone") || fields.key?("dst") || fields.key?("dst_active")
        clock = clock_values(fields)
        if clock
          updates.merge!(clock)
        else
          warn.call("MyBB cannot represent this time zone or daylight setting")
        end
      end
      if fields.key?("language") || fields.key?("locale")
        language = language_for(fields)
        if language && fits?("language", language)
          updates["language"] = language
        else
          warn.call("Matching MyBB language pack unavailable")
        end
      end
      FORMATS.each do |key, choices|
        next unless fields.key?(key)
        column = key.delete("_")
        index = choices.index(fields[key])
        if index && fits?(column, index.to_s)
          updates[column] = index.to_s
        else
          warn.call("MyBB cannot represent this #{key.tr('_', ' ')}")
        end
      end
      return if updates.empty?
      return warn.call("MyBB display settings storage unavailable") unless columns.key?("uid")
      @transactional ||= @db.require_transactional!(%w[users])
      @db.update("users", "uid", member, updates)
    end

    private

    def member_id?(id) = id.is_a?(Integer) && id.between?(1, 2**32 - 1)
    def slug?(name) = name.is_a?(String) && name.ascii_only? && SLUG.match?(name)

    def columns
      @columns ||= @db.query(<<~SQL).rows.filter_map do |name, type, length|
        SELECT column_name,data_type,character_maximum_length FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}users'
      SQL
        if %w[uid dst dstcorrection dateformat timeformat].include?(name) && %w[tinyint smallint mediumint int bigint].include?(type)
          [name, nil]
        elsif %w[timezone language dateformat timeformat].include?(name) && %w[char varchar tinytext text].include?(type)
          [name, length]
        end
      end.to_h
    end

    def fits?(column, value)
      columns.key?(column) && (!columns[column] || value.length <= columns[column])
    end

    def read_clock(native, fields, warn)
      hours = native["timezone"]
      hours = "0" if hours == ""
      offset = OFFSETS[hours.sub(/\A\+(?=\d)/, "")] if hours&.ascii_only?
      active = native.fetch("dst", 0)
      mode = native.fetch("dstcorrection", active)
      unless offset && [0, 1, 2].include?(mode) && [0, 1].include?(active) &&
          (mode == 2 || !native.key?("dst") || active == mode)
        return warn.call("Unsupported MyBB time offset or daylight setting omitted")
      end
      fields["offset"] = offset
      fields["dst"] = mode
      fields["dst_active"] = active if mode == 2 && native.key?("dst")
      fields["zone"] = "UTC" if offset.zero? && mode.zero?
    end

    def clock_values(fields)
      return unless fields.key?("offset") || fields.key?("zone")
      offset = fields.fetch("offset", 0)
      mode = fields.fetch("dst", 0)
      active = fields.fetch("dst_active", mode)
      return unless mode.is_a?(Integer) && active.is_a?(Integer)
      if fields.key?("zone")
        return unless %w[UTC Etc/UTC Etc/GMT].include?(fields["zone"]) && offset == 0 && mode == 0
      end
      return unless offset.is_a?(Integer) && [0, 1, 2].include?(mode) && [0, 1].include?(active)
      return unless mode == 2 || mode == active
      hours = OFFSETS.key(offset)
      return unless hours && fits?("timezone", hours)
      return if !mode.zero? && !columns.key?("dst")
      return if mode == 2 && !columns.key?("dstcorrection")

      { "timezone" => hours, "dstcorrection" => mode, "dst" => active }.slice(*columns.keys)
    end

    def language_for(fields)
      language = fields["language"]
      if fields.fetch("language_engine", fields["engine"]) == "mybb18" && language
        return "" if language == ""
        return language if slug?(language) && installed?(language)
        return
      end
      return "" if language == "" && !fields.key?("locale")
      PACKS.fetch(fields["locale"], []).find { |slug| installed?(slug) }
    end

    # MyBB stores language packs on disk. Check the descriptor and global
    # translations on the stopped clone, without loading or evaluating PHP.
    def installed?(slug)
      @packs.fetch(slug) do
        @packs[slug] = if @root&.absolute?
          dir = @root.join("inc/languages")
          [dir.join("#{slug}.php"), dir.join(slug, "global.lang.php")].all? do |file|
            file.realpath == file && file.file? && file.readable?
          end
        end
      rescue SystemCallError
        @packs[slug] = false
      end
    end
  end
end
