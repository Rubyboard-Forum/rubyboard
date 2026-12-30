require "json"
require "base64"

module BoardMove
  # The source parser's UID and bitfield refer to the original installation.
  # They never become instructions to a destination parser.
  module PostRendering
    KIND = "post_render".freeze
    PHPBB = %w[enable_bbcode enable_smilies enable_magic_url bbcode_uid bbcode_bitfield].freeze
    SMF = %w[smileys_enabled].freeze
    MYBB = %w[smilieoff].freeze

    def self.validate!(source)
      unless source.is_a?(Hash) && source.keys.sort == %w[engine fields] && ENGINES.include?(source["engine"])
        raise Invalid, "Invalid source for post rendering"
      end
      engine, fields = source.fetch_values("engine", "fields")
      names = engine.start_with?("phpbb") ? PHPBB : (engine == "mybb18" ? MYBB : SMF)
      unless fields.is_a?(Hash) && fields.any? && (fields.keys - names).empty? &&
          fields.all? { |name, value| valid_field?(name, value) }
        raise Invalid, "Invalid original post rendering settings"
      end
      source
    end

    def self.valid_field?(name, value)
      case name
      when "bbcode_uid"
        value.is_a?(String) && value.ascii_only? && /\A[a-z0-9]{0,8}\z/.match?(value)
      when "bbcode_bitfield"
        value.is_a?(String) && value.ascii_only? && value.bytesize <= 255 &&
          Base64.strict_encode64(Base64.strict_decode64(value)) == value
      else
        value.is_a?(Integer) && value.between?(0, 1)
      end
    rescue ArgumentError
      false
    end

    def self.unpack(value)
      raise Invalid, "Invalid protected post rendering" unless value.is_a?(String) && value.bytesize <= 1_024
      validate!(JSON.parse(value, max_nesting: 2, allow_duplicate_key: false))
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected post rendering"
    end

    def self.literal?(source)
      source.dig("fields", "enable_bbcode") == 0
    end

    def self.switches(source)
      fields = source.fetch("fields")
      smileys = case source.fetch("engine")
      when "mybb18" then fields.fetch("smilieoff") == 0
      when "smf20", "smf21" then fields.fetch("smileys_enabled") == 1
      else fields.fetch("enable_smilies", 1) == 1
      end
      { "smileys_enabled" => smileys, "auto_links_enabled" => fields.fetch("enable_magic_url", 1) == 1 }
    end
  end
end
