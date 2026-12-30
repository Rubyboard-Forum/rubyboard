module BoardMove
  # Source IDs describe historical subjects. No field in a move record grants
  # permissions on the destination by itself.
  module AccessRecord
    KINDS = %w[access_group access_member access_rule access_ban].freeze

    # Only explicit, unambiguous membership can be materialised. An SMF
    # post-count group is evidence of an automatic affiliation, not a
    # pending application. The same person can also have an explicit grant.
    class Memberships
      def initialize
        @state = {}
      end

      def add(row)
        return unless row["type"] == "access_member" && row["group"].positive?
        return if !row["active"] && row["table"] == "members" &&
          row["data"]["id_post_group"].to_s == row["group"].to_s

        pair = row.values_at("member", "group")
        @state[pair] = @state.fetch(pair, true) && row["active"]
      end

      def include?(row)
        @state[row.values_at("member", "group")] == true
      end
    end

    def self.kind?(row) = KINDS.include?(row["type"])

    def self.validate!(row)
      raise Invalid, "Invalid access record" unless kind?(row) && row["table"].is_a?(String) && row["data"].is_a?(Hash)
      %w[id group member forum starts ends].each do |field|
        next unless row.key?(field)
        unless row[field].is_a?(Integer) && row[field].between?(0, 2**63 - 1)
          raise Invalid, "Invalid access #{field}"
        end
      end
      if row["type"] == "access_group"
        raise Invalid, "Invalid imported group" unless row["id"].to_i.positive? && row["name"].is_a?(String)
      elsif row["type"] == "access_member"
        raise Invalid, "Invalid imported membership" unless row["member"].to_i.positive? && row.key?("group") && [true, false].include?(row["active"])
        validate_membership!(row)
      elsif row["type"] == "access_ban"
        raise Invalid, "Invalid imported restriction" unless [true, false].include?(row["active"])
      end
      row
    end

    def self.validate_membership!(row)
      data = row.fetch("data")
      fields = case row["table"]
      when "user_group" then { "user_id" => "member", "group_id" => "group" }
      when "members" then { "id_member" => "member" }
      when "users" then { "uid" => "member" }
      when "memberships" then { "member_id" => "member", "group_id" => "group" }
      else {}
      end
      if fields.any? { |raw, field| data.key?(raw) && data[raw].to_s != row[field].to_s }
        raise Invalid, "Conflicting membership IDs"
      end
      return unless row["table"] == "user_group" && row["active"]
      unless [0, "0"].include?(data["user_pending"])
        raise Invalid, "Unverified phpBB membership"
      end
    end

    def self.safe_group_name(row, limit)
      original = row.fetch("name").gsub(/[<>[:cntrl:]]/, " ").gsub(/\s+/, " ").strip
      # Keep the first import label on subsequent moves. The number in
      # the label is historical text, never an ID for granting access.
      label = original.match?(/\AImported [1-9]\d{0,18}: /) ? original : "Imported #{row.fetch('id')}: #{original}"
      label.slice(0, limit).rstrip
    end

    def self.active_direct_ban?(row)
      row["type"] == "access_ban" && row["active"] == true && row["member"].to_i.positive? &&
        row.fetch("starts", 0) <= Time.now.to_i && (row.fetch("ends", 0).zero? || row["ends"] > Time.now.to_i)
    end

    def self.active_global_ban?(row)
      active_direct_ban?(row) && row["forum"].to_i.zero?
    end
  end
end
