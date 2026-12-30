module BoardMove
  # The private bridge runs independently of Rails. Read only the public
  # fields below, never a generic copy of the source's configuration.
  module SiteSettingsRecord
    TEXT = %w[name tagline announcement].freeze
    PAGES = %w[topics_per_page posts_per_page].freeze
    CLOCK = %w[zone zone_label offset dst].freeze
    FIELDS = (TEXT + PAGES + CLOCK).freeze
    ENGINES = (BoardMove::ENGINES + ["rubyboard"]).freeze

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.sort == %w[engine fields type] &&
          row["type"] == "site_settings" && ENGINES.include?(row["engine"])
        raise Invalid, "Invalid board settings record"
      end
      validate_fields!(row["fields"])
    end

    def self.validate_fields!(fields)
      unless fields.is_a?(Hash) && fields.any? && (fields.keys - FIELDS).empty? &&
          fields.all? { |key, value| valid_field?(key, value) } && valid_clock?(fields)
        raise Invalid, "Invalid board setting or incompatible clock"
      end
      fields
    end

    def self.valid_field?(key, value)
      case key
      when "name", "tagline"
        single_line?(value, 255) && (key != "name" || !value.strip.empty?)
      when "announcement"
        value.is_a?(String) && value.valid_encoding? && value.length <= 4_000 &&
          !value.match?(/[[:cntrl:]&&[^\n\t]]/)
      when *PAGES then value.is_a?(Integer) && value.between?(1, 9999)
      when "zone"
        single_line?(value, 128) && /\A[A-Za-z0-9_+-]+(?:\/[A-Za-z0-9_+-]+)*\z/.match?(value)
      when "zone_label" then single_line?(value, 128) && !value.empty?
      when "offset" then value.is_a?(Integer) && value.between?(-840, 840)
      when "dst" then value.is_a?(Integer) && [0, 1].include?(value)
      else false
      end
    end

    def self.single_line?(value, limit)
      value.is_a?(String) && value.valid_encoding? && value.length <= limit && !value.match?(/[[:cntrl:]\u2028\u2029]/)
    end

    def self.valid_clock?(fields)
      case fields.slice(*CLOCK).keys.sort
      when [], %w[zone], %w[zone zone_label], %w[dst offset] then true
      else false
      end
    end
  end
end
