module BoardMove
  # The editor has smaller limits. Keep long, unfinished native text intact
  # for the author's private copy and for subsequent transfers.
  module PostDraft
    FIELDS = %w[type id member forum topic time subject body markup question options days expires_at smf_presentation].freeze
    module_function

    def adapter(db, engine)
      case engine
      when "mybb18"
        require_relative "mybb_post_drafts"
        MybbPostDrafts.new(db, engine)
      when "smf21"
        require_relative "smf_post_drafts"
        SmfPostDrafts.new(db, engine)
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        require_relative "phpbb_post_drafts"
        PhpbbPostDrafts.new(db, engine)
      end
    end

    def validate!(row)
      unless row.is_a?(Hash) && (row.keys - FIELDS).empty? &&
          %w[id member forum].all? { |key| positive?(row[key]) } && (row["topic"] == 0 || positive?(row["topic"])) &&
          row["topic"].is_a?(Integer) && timestamp?(row["time"]) &&
          (row["expires_at"].nil? || (timestamp?(row["expires_at"]) && row["expires_at"] > row["time"]))
        raise Invalid, "Invalid forum draft identity, destination or date"
      end
      unless %w[plain bbcode markdown].include?(row["markup"]) &&
          text?(row["subject"], 4096) && text?(row["body"], 500_000) &&
          { "question" => 160, "options" => 1200, "days" => 2 }.all? { |key, n| row[key].nil? || text?(row[key], n * 4) && row[key].length <= n }
        raise Invalid, "Invalid forum draft text"
      end
      if row.key?("smf_presentation") && !valid_smf_presentation?(row["smf_presentation"])
        raise Invalid, "Invalid native SMF draft presentation"
      end
      row
    end

    # These are inert origin settings, not permissions or publication
    # instructions. Retain even unusual stock flag bytes for private review.
    def valid_smf_presentation?(fields)
      fields.is_a?(Hash) && fields.any? && fields.all? { |key, value| valid_smf_presentation_field?(key, value) }
    end

    def valid_smf_presentation_field?(key, value)
      case key
      when "smileys_enabled", "locked", "is_sticky"
        value.is_a?(Integer) && value.between?(0, 255)
      when "icon"
        text?(value, 64) && (value.encoding == Encoding::UTF_8 || value.ascii_only?) && value.length <= 16
      else
        false
      end
    end

    def validate_file!(row)
      unless positive?(row["id"]) && positive?(row["draft"]) && timestamp?(row["time"]) &&
          text?(row["name"], 1024) && !row["name"].strip.empty? && [true, false].include?(row["released"])
        raise Invalid, "Invalid private draft file"
      end
      row
    end

    def positive?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    def timestamp?(time) = time.is_a?(Integer) && time.between?(0, 2**32 - 1)
    def text?(text, limit)
      text.is_a?(String) && text.valid_encoding? && text.bytesize <= limit && !text.include?("\0")
    end
  end
end
