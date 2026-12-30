require "cgi"

module BoardMove
  # Native configuration tables mix public preferences with credentials
  # and executable settings. Only look up literal keys from these adapters.
  class SiteSettingsTable
    LABELS = {
      "name" => "board name", "tagline" => "tagline", "announcement" => "announcement",
      "topics_per_page" => "topic page size", "posts_per_page" => "post page size"
    }.freeze
    CLOCK = %w[zone offset dst].freeze
    # Stock phpBB 3.0 guest time zones. MyBB adds +08:30.
    HOURS = ((-12..14).map(&:to_s) + %w[-9.5 -4.5 -3.5 3.5 4.5 5.5 5.75 6.5 8.75 9.5 10.5 11.5 12.75]).freeze

    def initialize(db, table:, key:, value:, names:, clock:)
      @db, @table, @key, @value = db, table, key, value
      @names, @clock = names, clock
    end

    def read(issue:)
      @seen = snapshot
      result = {}
      @names.each do |field, name|
        raw = @seen[name]&.first
        value = raw && decode(field, raw)
        if value
          result[field] = value
        else
          issue.call("site_settings", 0, "Missing, ambiguous or unsupported native #{LABELS.fetch(field)}")
        end
      end
      raw = @clock.map { |name| @seen[name]&.first }
      clock = decode_clock(*raw) if raw.all?
      if clock
        result.merge!(clock)
      else
        issue.call("site_settings", 0, "Missing, ambiguous or unsupported native time zone")
      end
      result
    end

    # The caller holds the import transaction. Lock and recheck all
    # selected rows. A fixed offset and its daylight flag are one change.
    def write(fields:, issue:)
      return if fields.empty?
      unless available?
        return issue.call("site_settings", 0, "Native board settings table unavailable")
      end
      @db.require_transactional!([@table])
      current = snapshot(lock: true)
      LABELS.each do |field, label|
        next unless fields.key?(field)
        name = @names[field]
        value = fields[field]
        next if !name && value == ""
        encoded = name && encode(field, value)
        unless encoded && change(current, { name => encoded })
          issue.call("site_settings", 0, "Native #{label} unavailable, changed or unrepresentable")
        end
      end
      if fields.keys.intersect?(CLOCK)
        values = encode_clock(fields)
        unless values && change(current, @clock.zip(values).to_h)
          issue.call("site_settings", 0, "Native time zone unavailable, changed or unrepresentable")
        end
      end
      nil
    end

    private

    def columns
      @columns ||= @db.query(<<~SQL).rows.to_h do |name, *spec|
        SELECT column_name,data_type,character_maximum_length,character_octet_length,character_set_name
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{@table}'
      SQL
        [name, spec]
      end
    end

    def available?
      %w[char varchar].include?(columns[@key]&.first) &&
        %w[varchar tinytext text mediumtext longtext].include?(columns[@value]&.first)
    end

    def snapshot(lock: false)
      return {} unless available?
      # MyBB does not require setting names to be unique. Refuse even
      # identical duplicates rather than guessing which row PHP would use.
      (@names.values + @clock).to_h do |key|
        result = @db.query(<<~SQL)
          SELECT CASE WHEN OCTET_LENGTH(#{@value})<=4096 THEN #{@value} END,#{identity}
          FROM {prefix}#{@table} WHERE BINARY #{@key}='#{key}' LIMIT 2 #{'FOR UPDATE' if lock}
        SQL
        if lock && !result.in_transaction?
          raise BoardTransfer::Invalid, "Native board settings require the import transaction"
        end
        rows = result.rows
        row = rows.first
        [key, (row if rows.size == 1 && row.first.is_a?(String) && row.first.valid_encoding? && valid_row?(row))]
      end
    end

    def change(current, changes)
      return false unless changes.all? do |key, value|
        current[key] && (!@seen || @seen[key] == current[key]) && fits?(value)
      end
      changes.each do |key, value|
        next if current.fetch(key).first == value
        result = @db.query(<<~SQL)
          UPDATE {prefix}#{@table} SET #{@value}=CONVERT(X'#{value.unpack1("H*")}' USING utf8mb4)
          WHERE BINARY #{@key}='#{key}'
        SQL
        raise BoardTransfer::Invalid, "Native board setting changed during transfer" unless result.affected_rows == 1
      end
      true
    end

    def fits?(value)
      _, chars, bytes, charset = columns.fetch(@value)
      return false if value.length > chars || value.bytesize > bytes
      return true if value.ascii_only? || charset == "utf8mb4"
      %w[utf8 utf8mb3].include?(charset) && !value.match?(/[\u{10000}-\u{10ffff}]/u)
    end

    def plain?(field, value)
      value.is_a?(String) && value.valid_encoding? && value.length <= 255 &&
        value == value.strip && (field != "name" || !value.match?(/\A[[:space:]]*\z/)) &&
        !value.match?(/[<>{}\p{C}\u2028\u2029]|\[\/?[a-zA-Z][^\]]*\]/u)
    end

    # One HTML decoding pass. The stock templates interpolate these
    # values in both element text and double-quoted attributes. Decline
    # ambiguous references rather than interpreting them a second time.
    def decode_text(raw)
      return if raw.match?(/["<>]|&(?!(?:amp|lt|gt|quot|apos|#\d{1,7}|#x[0-9a-fA-F]{1,6});)(?:[a-zA-Z0-9]{2}|#)/)
      return if raw.scan(/&#(x[0-9a-fA-F]+|\d+);/).any? do |(n)|
        point = n.start_with?("x") ? n.delete_prefix("x").hex : n.to_i
        point > 0x10ffff || point.between?(0xd800, 0xdfff)
      end
      CGI.unescapeHTML(raw)
    end

    def decode(field, raw)
      if field.end_with?("_per_page")
        raw.to_i if /\A[1-9]\d{0,3}\z/.match?(raw)
      else
        value = decode_text(raw)
        value if plain?(field, value)
      end
    end

    def encode(field, value)
      if field.end_with?("_per_page")
        value.to_s if value.is_a?(Integer) && value.between?(1, 9999)
      elsif plain?(field, value)
        raw = encode_text(value)
        raw if raw && decode_text(raw) == value
      end
    end

    def offsets
      @offsets ||= hours.to_h { |hour| [(Rational(hour) * 60).to_i, hour] }
    end

    def decode_clock(raw, dst)
      return unless /\A[+-]?\d{1,2}(?:\.\d{1,2})?\z/.match?(raw) && %w[0 1].include?(dst)
      offset = Rational(raw) * 60
      return unless offset.denominator == 1 && offsets.key?(offset.to_i)
      { "offset" => offset.to_i, "dst" => dst.to_i }
    end

    def encode_clock(fields)
      zone, offset = fields.values_at("zone", "offset")
      dst = fields.fetch("dst", 0)
      return unless dst.is_a?(Integer) && [0, 1].include?(dst)
      if zone
        return unless %w[UTC Etc/UTC Etc/GMT].include?(zone) && (offset.nil? || offset == 0) && dst.zero?
        offset = 0
      end
      return unless offset.is_a?(Integer) && offsets.key?(offset)
      [offsets.fetch(offset), dst.to_s]
    end
  end
end
