require "cgi"
require "json"
require "open3"
require "pathname"

module BoardMove
  # SMF keeps the board name in Settings.php, the default-theme slogan
  # in themes, and public news, pagination and clock settings in settings.
  # Do not copy arbitrary native settings or change visibility switches.
  class SmfSiteSettings
    SETTINGS = %w[defaultMaxTopics defaultMaxMessages default_timezone time_offset news allow_guestAccess theme_guests smiley_enable].freeze
    THEME = %w[site_slogan enable_news show_newsfader].freeze
    PAGES = { "topics_per_page" => "defaultMaxTopics", "posts_per_page" => "defaultMaxMessages" }.freeze
    CLOCK = %w[zone offset dst].freeze
    SMILEYS = [">:D", ":D", "::)", ">:(", ":))", ":)", ";)", ";D", ":(", ":o", "8)", ":P", "???",
      ":-[", ":-X", ":-*", ":'(", ":-\\", "^-^", "O0", "C:-)", "0:)", "O:-)"].freeze
    LINK = /(?:\b[a-z][a-z0-9+.-]*:[^\p{Space}]|\bwww\.|[\p{Alnum}_-]+\.[\p{L}]|@)/i
    ENTITY = /&(?:amp|lt|gt|quot|apos|nbsp|#\d{1,7}|#[xX][0-9a-fA-F]{1,6});/
    ENTITIES = { "&amp;" => "&", "&lt;" => "<", "&gt;" => ">", "&quot;" => '"', "&apos;" => "'", "&nbsp;" => "\u00a0" }.freeze
    ZONE = /\A[A-Za-z0-9_+-]+(?:\/[A-Za-z0-9_+-]+)*\z/
    UTC = %w[UTC Etc/UTC GMT Etc/GMT Etc/GMT0 Etc/GMT+0 Etc/GMT-0 GMT0 UCT Etc/UCT Zulu Etc/Zulu Universal Etc/Universal Greenwich Etc/Greenwich].freeze
    # This program lexes the supplied bytes as PHP source. It never includes,
    # requires or evaluates them. Only one direct top-level literal mbname
    # assignment can produce output; unknown/dynamic assignments are omitted.
    NAME_TOKENIZER = <<~'PHP'.freeze
      try {
        $source = stream_get_contents(STDIN);
        $tokens = token_get_all($source, TOKEN_PARSE);
        $parts = array();
        foreach ($tokens as $token) {
          if (is_array($token) && in_array($token[0], array(T_WHITESPACE, T_COMMENT, T_DOC_COMMENT))) continue;
          $parts[] = $token;
        }
        $text = function($token) { return is_array($token) ? $token[1] : $token; };
        $value = null;
        $depth = 0;
        $assignments = 0;
        foreach ($parts as $index => $token) {
          if ($token === '{') ++$depth;
          if ($token === '}') --$depth;
          if (is_array($token) && in_array($token[0], array(T_INCLUDE,T_INCLUDE_ONCE,T_REQUIRE,T_REQUIRE_ONCE,T_EVAL))) {
            // The one include in stock SMF 2.1 loads the DB error timestamp.
            // No other runtime includes or evaluation are needed for a
            // standalone native configuration literal.
            $statement = '';
            for ($i=$index; $i<count($parts) && $i<$index+40; ++$i) {
              $statement .= $text($parts[$i]);
              if ($parts[$i] === ';') break;
            }
            if ($statement !== "include((isset(\$cachedir)?\$cachedir:dirname(__FILE__)).'/db_last_error.php');") exit(2);
          }
          if (!is_array($token)) {
            if ($token === '$') exit(2);
            continue;
          }
          if ($token[0] === T_VARIABLE && $token[1] === '$GLOBALS') exit(2);
          if ($token[0] === T_STRING && in_array(strtolower($token[1]), array('extract','parse_str','compact'))) exit(2);
          if ($token[0] !== T_VARIABLE || $token[1] !== '$mbname') continue;
          ++$assignments;
          $before = $parts[$index-1] ?? null;
          $literal = $parts[$index+2] ?? null;
          if ($depth !== 0 || !($before === ';' || (is_array($before) && $before[0] === T_OPEN_TAG)) ||
              ($parts[$index+1] ?? null) !== '=' || !is_array($literal) || $literal[0] !== T_CONSTANT_ENCAPSED_STRING ||
              ($parts[$index+3] ?? null) !== ';') exit(2);
          $raw = $literal[1];
          $quote = $raw[0];
          if ($quote !== "'" && $quote !== '"') exit(2);
          $value = '';
          for ($i=1; $i<strlen($raw)-1; ++$i) {
            $char = $raw[$i];
            if ($char !== '\\') { $value .= $char; continue; }
            $next = $raw[++$i];
            if ($next === '\\' || $next === $quote || ($quote === '"' && $next === '$')) {
              $value .= $next;
            } elseif ($quote === "'") {
              $value .= '\\' . $next;
            } else {
              // Complex double-quoted PHP escapes are not plain literals.
              exit(2);
            }
          }
        }
        if ($assignments !== 1 || $value === null) exit(2);
        $json = json_encode($value);
        if ($json === false) exit(2);
        echo $json;
      } catch (Throwable $error) { exit(2); }
    PHP

    def initialize(db, engine)
      raise BoardTransfer::Invalid, "Unknown SMF site profile" unless %w[smf20 smf21].include?(engine)
      @db, @engine = db, engine
      @root = Pathname.new(ENV["MEDIA_ROOT"]) if ENV["MEDIA_ROOT"] && !ENV["MEDIA_ROOT"].empty?
      @columns = {}
      @zones = {}
    end

    def read(issue:)
      @seen = snapshot
      fields = {}
      name = configuration_name
      if name
        fields["name"] = name
        review(issue, "Native forum name contains XML-sensitive characters; review before manual SMF replay") unless native_name_safe?(name)
      else
        review(issue, "Literal SMF forum name unavailable in Settings.php; review manually")
      end
      if (slogan = slogan_text(@seen.dig("themes", "site_slogan")))
        fields["tagline"] = slogan
        review_theme(issue, @seen)
      else
        review(issue, "Missing, ambiguous or non-plain default-theme SMF slogan")
      end
      PAGES.each do |field, native|
        size = page_size(@seen.dig("settings", native))
        size ? fields[field] = size : review(issue, "Missing, ambiguous or unsupported SMF #{field == 'topics_per_page' ? 'topic' : 'post'} page size")
      end
      if (announcement = read_news(@seen))
        fields["announcement"] = announcement
      else
        review(issue, "SMF news unavailable, not public or not a single plain item")
      end
      if (clock = decode_clock(@seen.fetch("settings")))
        fields.merge!(clock)
      else
        review(issue, "Missing, ambiguous or unsupported SMF board time zone")
      end
      fields
    end

    def write(fields:, issue:)
      return if fields.empty?
      if fields.key?("name") && fields["name"] != configuration_name
        if name_text?(fields["name"]) && native_name_safe?(fields["name"])
          review(issue, "Set forum name manually in SMF Admin > Configuration > Server Settings > General; Settings.php was not changed")
        else
          review(issue, "Forum name requires manual review for SMF XML and display safety; Settings.php was not changed")
        end
      end
      mutates_settings = fields.keys.intersect?(PAGES.keys + CLOCK + ["announcement"])
      mutates_theme = fields.key?("tagline")
      locks = []
      locks << "settings" if mutates_settings && available?("settings")
      locks << "themes" if (mutates_theme || fields.key?("announcement")) && available?("themes")
      @db.require_transactional!(locks) if locks.any?
      current = snapshot(lock: locks)
      changed = false
      PAGES.each do |field, native|
        next unless fields.key?(field)
        size = fields[field]
        if size.is_a?(Integer) && size.between?(1, 999) && change(current, "settings", { native => size.to_s })
          changed = true if current.dig("settings", native) != size.to_s
        else
          review(issue, "Native SMF #{field == 'topics_per_page' ? 'topic' : 'post'} page size unavailable, changed or outside 1–999")
        end
      end
      if fields.key?("tagline")
        value = fields["tagline"]
        raw = encode_slogan(value)
        if raw && change(current, "themes", { "site_slogan" => raw })
          changed = true if current.dig("themes", "site_slogan") != raw
          review_theme(issue, current)
        else
          review(issue, "Default-theme SMF slogan unavailable, changed or unrepresentable; review in Theme Settings")
        end
      end
      if fields.key?("announcement")
        value = fields["announcement"]
        raw = encode_news(value, current)
        if raw && public_news?(current) && news_context_unchanged?(current) && change(current, "settings", { "news" => raw })
          changed = true if current.dig("settings", "news") != raw
        else
          review(issue, "SMF announcement unavailable, changed, not public or not a single plain item; review News settings")
        end
      end
      if fields.keys.intersect?(CLOCK)
        clock = encode_clock(fields)
        if clock && change(current, "settings", clock)
          changed = true if clock.any? { |key, value| current.dig("settings", key) != value }
          review(issue, "SMF stores a fixed effective offset without a separate daylight switch") if fields["dst"] == 1
        else
          review(issue, "Native SMF board time zone unavailable, changed or unrepresentable")
        end
      end
      review(issue, "Clear SMF settings and theme caches before restarting the clone") if changed
      nil
    end

    private

    def modern? = @engine == "smf21"
    def review(issue, reason) = issue.call("site_settings", 0, reason)

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, *spec|
        SELECT column_name,data_type,character_maximum_length,character_octet_length,character_set_name
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
        [name, spec]
      end
    end

    def available?(table)
      definition = columns(table)
      return false unless %w[char varchar].include?(definition["variable"]&.first) &&
        %w[char varchar tinytext text mediumtext longtext].include?(definition["value"]&.first)
      table != "themes" || %w[id_theme id_member].all? { |key| %w[tinyint smallint mediumint int bigint].include?(definition[key]&.first) }
    end

    def scope(table, key, exact: true)
      theme = table == "themes" ? "id_theme=1 AND id_member=0 AND " : ""
      condition = exact ? "BINARY variable='#{key}'" : "LOWER(variable)='#{key.downcase}'"
      "#{theme}#{condition}"
    end

    def snapshot(lock: [])
      { "settings" => SETTINGS, "themes" => THEME }.to_h do |table, keys|
        values = if available?(table)
          keys.to_h do |key|
            max = key == "news" ? 65_535 : 4096
            result = @db.query(<<~SQL)
              SELECT variable, CASE WHEN OCTET_LENGTH(value)<=#{max} THEN value END
              FROM {prefix}#{table} WHERE #{scope(table, key, exact: false)} LIMIT 2 #{'FOR UPDATE' if lock.include?(table)}
            SQL
            if lock.include?(table) && !result.in_transaction?
              raise BoardTransfer::Invalid, "Native board settings require the import transaction"
            end
            row = result.rows.first
            [key, (row[1] if result.rows.size == 1 && row[0] == key && row[1].is_a?(String) && row[1].valid_encoding?)]
          end
        else
          {}
        end
        [table, values]
      end
    end

    def change(current, table, changes)
      return false unless changes.all? do |key, value|
        current.dig(table, key) && (!@seen || @seen.dig(table, key) == current.dig(table, key)) && fits?(table, value)
      end
      changes.each do |key, value|
        next if current.dig(table, key) == value
        result = @db.query("UPDATE {prefix}#{table} SET value=CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4) WHERE #{scope(table, key)}")
        raise BoardTransfer::Invalid, "Native SMF board setting changed during transfer" unless result.affected_rows == 1
      end
      true
    end

    def fits?(table, value)
      _, chars, bytes, charset = columns(table).fetch("value", [])
      return false unless chars && bytes && value.length <= chars && value.bytesize <= bytes
      return true if value.ascii_only? || charset == "utf8mb4"
      %w[utf8 utf8mb3].include?(charset) && !value.match?(/[\u{10000}-\u{10ffff}]/u)
    end

    def plaintext?(value, limit)
      value.is_a?(String) && value.valid_encoding? && value.length <= limit && !value.match?(/[\p{C}\u2028\u2029]/u)
    end

    def name_text?(value)
      plaintext?(value, 255) && !value.strip.empty? && !value.match?(/[<>]/)
    end

    def native_name_safe?(value) = !value.match?(/[&"\\]/)

    def configuration_name
      return unless @root&.absolute? && @root.directory? && @root.realpath == @root
      file = @root.join("Settings.php")
      return unless file.file? && file.realpath == file
      content = File.open(file, File::RDONLY | File::NOFOLLOW) do |stream|
        before = stream.stat
        return unless before.file? && before.size.between?(1, 256 * 1024)
        raw = stream.read(before.size + 1)
        after = stream.stat
        return unless raw.bytesize == before.size && before.mtime == after.mtime && before.size == after.size && file.stat.ino == before.ino
        raw
      end
      commands = [ENV["PHP"], "php", "php8.5", "php8.4", "php8.3", "php8.2", "php8.1", "php8.0", "php7.4"].compact.uniq
      commands.each do |command|
        begin
          output, _, status = Open3.capture3(command, "-d", "display_errors=0", "-d", "log_errors=0", "-d", "auto_prepend_file=", "-d", "auto_append_file=", "-r", NAME_TOKENIZER, stdin_data: content)
          next unless status.success? && output.bytesize <= 4096
          name = JSON.parse(output)
          return name if name_text?(name)
          return
        rescue Errno::ENOENT, JSON::ParserError
          next
        end
      end
      nil
    rescue SystemCallError, ArgumentError
      nil
    end

    # One HTML-entity pass for settings actually rendered as HTML text.
    # Reject real markup, unknown/semicolonless references and HTML's
    # control/invalid numeric substitutions rather than guessing display.
    def decode_text(raw)
      return unless raw.is_a?(String) && raw.valid_encoding? && !raw.match?(/[<>]/)
      return if raw.gsub(ENTITY, "").match?(/&(?:#|[a-zA-Z0-9]{2}|[a-zA-Z];)/)
      valid = true
      value = raw.gsub(ENTITY) do |entity|
        next ENTITIES[entity] if ENTITIES.key?(entity)
        number = entity.delete_prefix("&#").delete_suffix(";")
        point = number.match?(/\A[xX]/) ? number[1..].hex : number.to_i
        if point < 32 || point.between?(127, 159) || point.between?(0xd800, 0xdfff) || point > 0x10ffff
          valid = false
          entity
        else
          [point].pack("U")
        end
      end
      value if valid
    end

    def slogan_text(raw)
      return "" if raw == "0" # stock template displays the logo for empty('0')
      text = decode_text(raw)
      text if plaintext?(text, 255)
    end

    def encode_slogan(value)
      return unless plaintext?(value, 255)
      raw = CGI.escapeHTML(value)
      raw = "&#48;" if value == "0"
      raw = numeric_text(raw, non_ascii: true) unless fits?("themes", raw)
      raw if decode_text(raw) == value
    end

    def page_size(value)
      value.to_i if value.is_a?(String) && /\A[1-9]\d{0,2}\z/.match?(value)
    end

    def public_news?(snapshot)
      settings = snapshot.fetch("settings")
      theme = snapshot.fetch("themes")
      settings["allow_guestAccess"] == "1" && settings["theme_guests"] == "1" &&
        (theme["enable_news"] == "1" || theme["show_newsfader"] == "1")
    end

    def news_context_unchanged?(current)
      return true unless @seen
      %w[allow_guestAccess theme_guests smiley_enable].all? { |key| current.dig("settings", key) == @seen.dig("settings", key) } &&
        %w[enable_news show_newsfader].all? { |key| current.dig("themes", key) == @seen.dig("themes", key) }
    end

    def review_theme(issue, snapshot)
      unless [nil, "", "0", "1"].include?(snapshot.dig("settings", "theme_guests"))
        review(issue, "SMF default-theme slogan may differ in the active guest theme")
      end
    end

    def smiley_codes(snapshot)
      codes = SMILEYS
      value = snapshot.dig("settings", "smiley_enable")
      custom_schema = columns("smileys").key?("code")
      if (value.nil? && custom_schema) || (value && value != "" && value != "0")
        return unless custom_schema
        rows = @db.query("SELECT CASE WHEN OCTET_LENGTH(code)<=255 THEN code END FROM {prefix}smileys LIMIT 1001").rows.flatten
        return if rows.size > 1000 || rows.any? { |code| !code.is_a?(String) || code.empty? }
        codes = codes + rows
      end
      codes.flat_map do |code|
        escaped = CGI.escapeHTML(code)
        [code, escaped, escaped.gsub(/&#(\d{2});/, '&#0\1;')]
      end.uniq
    end

    def unsafe_news?(raw, snapshot)
      return true if raw.match?(/[<>\[\]]|&lt;/i) || raw.match?(LINK)
      codes = smiley_codes(snapshot)
      !codes || codes.any? { |code| raw.include?(code) }
    end

    def read_news(snapshot)
      raw = snapshot.dig("settings", "news")
      return unless raw && public_news?(snapshot)
      lines = raw.gsub("\r\n", "\n").split("\n").map(&:strip).reject(&:empty?)
      return if lines.any? { |line| line.include?("\r") }
      return "" if lines.empty? || (modern? && lines == ["0"])
      return unless lines.size == 1
      line = lines.first
      return if unsafe_news?(line, snapshot)
      text = decode_text(line)
      text if plaintext?(text, 4000)
    end

    def numeric_text(text, non_ascii: false)
      text.each_char.map do |char|
        if non_ascii ? !char.ascii_only? : char != " "
          "&##{char.ord};"
        else
          char
        end
      end.join
    end

    def encode_news(value, snapshot)
      return unless plaintext?(value, 4000) && value == value.strip
      raw = CGI.escapeHTML(value).gsub("&lt;", "&#60;").gsub("&gt;", "&#62;").gsub("[", "&#91;").gsub("]", "&#93;")
      if value == "0" || unsafe_news?(raw, snapshot) || !fits?("settings", raw)
        raw = numeric_text(value)
      end
      raw if !unsafe_news?(raw, snapshot) && decode_text(raw) == value
    end

    def zone?(name)
      return true if name == "UTC"
      return false unless name.is_a?(String) && name.ascii_only? && name.bytesize <= 128 && ZONE.match?(name)
      return false if %w[posix right localtime posixrules Factory].include?(name.split("/").first)
      @zones.fetch(name) do
        root = Pathname.new("/usr/share/zoneinfo").realpath
        path = root.join(name).realpath
        @zones[name] = path.to_s.start_with?(root.to_s + "/") && path.file? && File.binread(path, 4) == "TZif"
      rescue SystemCallError
        @zones[name] = false
      end
    end

    def canonical_zone?(zone)
      return true if zone == "UTC"
      @canonical_zones ||= File.readlines("/usr/share/zoneinfo/zone.tab", chomp: true).filter_map { |line| line.split("\t")[2] unless line.start_with?("#") }
      @canonical_zones.include?(zone) && zone?(zone)
    rescue SystemCallError
      false
    end

    def fixed_offset(zone)
      return 0 if UTC.include?(zone)
      match = /\AEtc\/GMT([+-])([1-9]|1[0-4])\z/.match(zone.to_s)
      return unless match
      match[2].to_i * 60 * (match[1] == "+" ? -1 : 1)
    end

    def hour_minutes(value)
      return unless value.is_a?(String) && /\A[+-]?\d+(?:\.\d+)?\z/.match?(value)
      minutes = Rational(value) * 60
      rounded = minutes.round
      rounded if rounded.between?(-1440, 1440) && (minutes - rounded).abs <= Rational(1, 1000)
    rescue ArgumentError
      nil
    end

    def decode_clock(settings)
      zone = settings["default_timezone"]
      if modern?
        return { "zone" => zone } if canonical_zone?(zone)
        return
      end
      return unless zone?(zone)
      offset = hour_minutes(settings["time_offset"])
      return if offset.nil?
      return { "zone" => zone } if offset.zero?
      base = fixed_offset(zone)
      return unless base && (base + offset).between?(-840, 840)
      { "offset" => base + offset, "dst" => 0 }
    end

    def encode_clock(fields)
      if fields.key?("zone")
        return if fields.key?("offset") || fields.key?("dst")
        zone = fields["zone"]
        if modern?
          zone = "UTC" if UTC.include?(zone)
          return { "default_timezone" => zone } if canonical_zone?(zone)
        elsif zone?(zone)
          return { "default_timezone" => zone, "time_offset" => "0" }
        end
      else
        offset, dst = fields.values_at("offset", "dst")
        return unless offset.is_a?(Integer) && offset.between?(-840, 840) && [0, 1].include?(dst)
        effective = offset + dst * 60
        if modern?
          return { "default_timezone" => "UTC" } if effective.zero?
        elsif effective.between?(-840, 840)
          return { "default_timezone" => "UTC", "time_offset" => (effective / 60.0).to_s }
        end
      end
      nil
    end
  end
end
