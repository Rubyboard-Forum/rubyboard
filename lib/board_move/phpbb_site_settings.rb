require "set"
require_relative "site_settings_table"

module BoardMove
  class PhpbbSiteSettings < SiteSettingsTable
    NAMES = { "name" => "sitename", "tagline" => "site_desc",
      "topics_per_page" => "topics_per_page", "posts_per_page" => "posts_per_page" }.freeze

    def initialize(db, engine)
      raise BoardTransfer::Invalid, "Unknown phpBB profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      @engine = engine
      keys = legacy? ? %w[board_timezone board_dst] : %w[board_timezone]
      super(db, table: "config", key: "config_name", value: "config_value", names: NAMES, clock: keys)
    end

    private

    def legacy? = @engine == "phpbb30"
    def hours = HOURS
    def identity = columns.key?("is_dynamic") ? "is_dynamic" : "0"
    def valid_row?(row) = row[1] == 0

    # Stock ACP applies htmlspecialchars(ENT_COMPAT). The values are
    # interpolated directly into titles, headings and attribute values.
    def encode_text(value)
      raw = CGI.escapeHTML(value).gsub("&#39;", "'")
      # phpBB 3.3's ACP uses decimal numeric references for astral text.
      raw = raw.gsub(/[\u{10000}-\u{10ffff}]/u) { |char| "&##{char.ord};" } if @engine == "phpbb33"
      raw if raw.length <= 255
    end

    def decode_clock(raw, dst = nil)
      return super if legacy?
      return { "zone" => raw } if named_zone?(raw)
      if (match = /\A([+-])(\d{2}):([0-5]\d)\z/.match(raw))
        minutes = match[2].to_i * 60 + match[3].to_i
        return unless minutes <= 840
        { "offset" => match[1] == "-" ? -minutes : minutes, "dst" => 0 }
      end
    end

    def encode_clock(fields)
      return super if legacy?
      zone, offset = fields.values_at("zone", "offset")
      return unless fields.fetch("dst", 0).eql?(0)
      if fields.key?("zone")
        return [zone] if named_zone?(zone) && !fields.key?("offset")
      elsif offset.is_a?(Integer) && offset.abs <= 840
        return [format("%s%02d:%02d", offset.negative? ? "-" : "+", offset.abs / 60, offset.abs % 60)]
      end
      nil
    end

    def named_zone?(name)
      return true if name == "UTC"
      return false unless name.is_a?(String) && name.ascii_only? && /\A[A-Za-z0-9_+-]+(?:\/[A-Za-z0-9_+-]+)+\z/.match?(name)
      @zones ||= begin
        names = Set.new
        if File.file?("/usr/share/zoneinfo/tzdata.zi")
          File.foreach("/usr/share/zoneinfo/tzdata.zi") do |line|
            type, target, alias_name = line.split(" ", 4)
            names << target if %w[Z Zone].include?(type)
            names << alias_name if %w[L Link].include?(type)
          end
        else
          File.foreach("/usr/share/zoneinfo/zone.tab") do |line|
            names << line.split("\t")[2]&.strip unless line.start_with?("#")
          end
        end
        names
      rescue SystemCallError
        Set.new
      end
      @zones.include?(name)
    end
  end
end
