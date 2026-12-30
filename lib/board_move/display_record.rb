require_relative "alert_settings"

module BoardMove
  # The private bridge also runs without Rails. Keep the record small and
  # explicit so a source setting cannot assign a role or enable mail.
  module DisplayRecord
    CLOCK = %w[clock_engine zone zone_label zone_inherited offset dst dst_active relative_offset site_zone site_offset].freeze
    LANGUAGE = %w[language_engine language locale].freeze
    FORMAT = %w[format_engine date_format time_format].freeze
    STYLE = %w[theme avatar].freeze
    FIELDS = (%w[engine alerts] + CLOCK + LANGUAGE + FORMAT + STYLE).freeze
    ZONE = /\A[A-Za-z0-9_+-]+(?:\/[A-Za-z0-9_+-]+)*\z/
    ENGINES = (BoardMove::ENGINES + ["rubyboard"]).freeze

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.sort == %w[member settings type] && row["type"] == "display" &&
          row["member"].is_a?(Integer) && row["member"].between?(1, 2**63 - 1)
        raise Invalid, "Invalid member display record"
      end
      validate_fields!(row["settings"])
    end

    def self.validate_fields!(fields)
      unless fields.is_a?(Hash) && fields.size > 1 && ENGINES.include?(fields["engine"]) &&
          (fields.keys - FIELDS).empty? && fields.all? { |key, value| valid_field?(key, value) }
        raise Invalid, "Invalid member display settings"
      end
      fields
    end

    def self.valid_field?(key, value)
      case key
      when "engine", "format_engine", "language_engine", "clock_engine" then ENGINES.include?(value)
      when "alerts" then AlertSettings.valid?(value)
      when "zone", "site_zone" then text?(value, 128) && ZONE.match?(value)
      when "zone_label" then text?(value, 128) && !value.empty?
      when "language" then text?(value, 80) && /\A[A-Za-z0-9_+-]*\z/.match?(value)
      when "locale" then %w[en en-GB es-ES].include?(value)
      when "theme" then %w[classic blue midnight].include?(value)
      when "avatar" then %w[fox brown gold blue red green].include?(value)
      when "date_format", "time_format" then text?(value, 128)
      when "offset" then value.is_a?(Integer) && value.between?(-840, 840)
      when "site_offset", "relative_offset" then value.is_a?(Integer) && value.between?(-1440, 1440)
      when "zone_inherited" then value == true || value == false
      when "dst" then value.is_a?(Integer) && value.between?(0, 2)
      when "dst_active" then value.is_a?(Integer) && value.between?(0, 1)
      else false
      end
    end

    def self.text?(value, length)
      value.is_a?(String) && value.valid_encoding? && value.bytesize <= length && !value.match?(/[[:cntrl:]]/)
    end
  end
end
