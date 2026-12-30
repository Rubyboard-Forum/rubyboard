module BoardMove
  # Historical evidence only. References are source numbers, never local
  # identities. No part of the record is a display or parser instruction.
  module MailDetails
    PHPBB = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    PHPBB_EDIT = %w[icon_id message_edit_reason message_edit_user message_edit_time message_edit_count bbcode_bitfield].freeze
    PHPBB_SWITCHES = %w[enable_bbcode enable_magic_url enable_sig enable_smilies].freeze
    PHPBB_COLUMNS = (PHPBB_EDIT + PHPBB_SWITCHES + %w[bbcode_uid]).freeze
    MYBB_COLUMNS = %w[icon smilieoff includesig].freeze
    FLAGS = (PHPBB_SWITCHES + %w[smilieoff includesig]).freeze
    TEXT = %w[message_edit_reason bbcode_bitfield bbcode_uid from_name].freeze

    def self.validate!(details)
      unless details.is_a?(Hash) && details.size == 2 && details.key?("engine") && details["fields"].is_a?(Hash)
        raise Invalid, "Invalid private letter details"
      end
      fields = details["fields"]
      columns = case details["engine"]
      when *PHPBB then PHPBB_COLUMNS
      when "mybb18" then MYBB_COLUMNS
      when "smf20", "smf21" then ["from_name"]
      else raise Invalid, "Unknown private letter detail profile"
      end
      unless fields.any? && (fields.keys - columns).empty? && fields.all? { |key, value| valid_field?(key, value) }
        raise Invalid, "Invalid private letter detail fields"
      end
      details
    end

    def self.valid_field?(key, value)
      if FLAGS.include?(key)
        value.is_a?(Integer) && value.between?(0, 1)
      elsif TEXT.include?(key)
        value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
          value.size <= (key == "bbcode_uid" ? 8 : 255) && !value.include?("\0")
      else
        limit = %w[icon message_edit_count].include?(key) ? 65_535 : 4_294_967_295
        value.is_a?(Integer) && value.between?(0, limit)
      end
    end

    def self.capture!(row, engine, fields, issue:)
      return if fields.empty?
      details = validate!("engine" => engine, "fields" => fields)
      # A RubyBoard writer disables formatting and MyBB emoticons.
      # Never synthesize evidence solely from the writer's safe fallback.
      changed = fields.any? do |key, value|
        key == "smilieoff" ? value != 1 : value != 0 && value != ""
      end
      row["details"] = details if changed
    rescue Invalid
      issue.call("mail_details", row.fetch("id"), "Malformed private letter details omitted")
    end
  end
end
