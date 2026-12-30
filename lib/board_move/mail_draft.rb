module BoardMove
  # A draft is private writing. The address list records intent only.
  # The source type for a reply is needed because RubyBoard's two mail
  # tables have independent identifiers.
  module MailDraft
    FIELDS = %w[type id member time subject body to bcc reply reply_type imported_until].freeze
    module_function

    def adapter(db, engine)
      case engine
      when "mybb18"
        require_relative "mybb_mail_drafts"
        MybbMailDrafts.new(db, engine)
      when "smf21"
        require_relative "smf_mail_drafts"
        SmfMailDrafts.new(db, engine)
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        require_relative "phpbb_mail_drafts"
        PhpbbMailDrafts.new(db, engine)
      end
    end

    def validate!(row)
      validate_envelope!(row, FIELDS)
      unless text?(row["subject"], 4096) && text?(row["body"], 500_000) &&
          (!row["subject"].strip.empty? || !row["body"].strip.empty?)
        raise Invalid, "Invalid or empty private draft"
      end
      row
    end

    def validate_envelope!(row, allowed)
      unless row.is_a?(Hash) && (row.keys - allowed).empty? && id?(row["id"]) && id?(row["member"]) &&
          timestamp?(row["time"]) && (!row.key?("imported_until") || timestamp?(row["imported_until"]))
        raise Invalid, "Invalid private draft identity or date"
      end
      unless row["to"].is_a?(Array) && row["bcc"].is_a?(Array)
        raise Invalid, "Invalid private draft addresses"
      end
      ids = row["to"] + row["bcc"]
      unless ids.size <= 4096 && ids.uniq.size == ids.size && ids.all? { |id| id?(id) }
        raise Invalid, "Invalid private draft recipients"
      end
      if row.key?("reply") && !id?(row["reply"])
        raise Invalid, "Invalid private draft reply"
      end
      if row.key?("reply_type") && (!row.key?("reply") || !%w[message mail_item].include?(row["reply_type"]))
        raise Invalid, "Invalid private draft reply type"
      end
      row
    end

    def remap(row, &map)
      row.merge("member" => map.call(row["member"]), "to" => row["to"].map(&map), "bcc" => row["bcc"].map(&map))
    end

    def id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    def timestamp?(time) = time.is_a?(Integer) && time.between?(0, 2**32 - 1)
    def text?(text, limit)
      text.is_a?(String) && text.valid_encoding? && text.bytesize <= limit && !text.include?("\0")
    end
  end
end
