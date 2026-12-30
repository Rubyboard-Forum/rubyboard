require "set"
require_relative "phpbb_inbox_rules"
require_relative "smf_inbox_rules"
require_relative "mybb_buddy_requests"

module BoardMove
  # The source rule can contain references to old groups, people and
  # folders. Preserve them as evidence only. Never feed them to a parser.
  module InboxRecord
    FIELDS = %w[catalog engine fields kind member origin_id type].freeze

    def self.adapter(engine)
      case engine
      when "mybb18" then MybbBuddyRequests
      when "smf20", "smf21" then SmfInboxRules
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33" then PhpbbInboxRules
      else raise Invalid, "Unsupported inbox source"
      end
    end

    def self.validate!(row)
      raise Invalid, "Invalid archived inbox record" unless row.is_a?(Hash)
      engine = row["engine"]
      request = engine == "mybb18"
      fields = request ? FIELDS + ["peer"] : FIELDS
      unless row["type"] == "inbox_record" && row["kind"] == (request ? "buddy_request" : "rule") &&
          row.keys.sort == fields.sort && row["catalog"].is_a?(String) && /\A[a-f0-9]{32}\z/.match?(row["catalog"]) &&
          row["fields"].is_a?(Hash) && row["origin_id"].is_a?(Integer) &&
          row["origin_id"].between?(1, engine.to_s.start_with?("phpbb") ? 16_777_215 : 4_294_967_295) &&
          id?(row["member"]) && (!request || (id?(row["peer"]) && row["peer"] != row["member"]))
        raise Invalid, "Invalid archived inbox record"
      end
      adapter(engine).validate!(row.fetch("fields"), engine)
      row
    end

    def self.id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)

    class Sequence
      def initialize
        @ids = Set.new
      end

      def accept(row)
        InboxRecord.validate!(row)
        @engine ||= row["engine"]
        unless @engine == row["engine"] && @ids.add?(row["origin_id"])
          raise Invalid, "Duplicate entry or inconsistent engine in an inbox archive"
        end
      end

      def finish! = nil
    end
  end
end
