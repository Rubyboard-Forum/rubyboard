require "base64"
require_relative "inbox_record"

module BoardMove
  # Encode variable text before the history JSON envelope. Even two full
  # SMF TEXT fields consisting entirely of control bytes fit a single row.
  module ProtectedInbox
    KEYS = %w[catalog engine fields owner peer target].freeze

    def self.build(row, engine:, member:, peer:, owner:, target:)
      InboxRecord.validate!(row)
      fields = row.fetch("fields").transform_values do |value|
        value.is_a?(String) ? Base64.strict_encode64(value) : value
      end
      data = row.slice("engine", "catalog").merge("fields" => JSON.generate(fields),
        "owner" => owner, "peer" => peer, "target" => target)
      record = { "kind" => "inbox_original", "table" => "inbox_records", "id" => row.fetch("origin_id"),
        "member" => member, "time" => Time.now.to_i, "data" => data }
      HistoryRecord.build(record, engine: engine, origin: row.fetch("catalog"))
    end

    def self.unpack(row)
      data = row.fetch("data")
      peer = data["peer"]
      unless row["kind"] == "inbox_original" && row["table"] == "inbox_records" && ENGINES.include?(row["engine"]) &&
          row["original"] == { "member" => row["member"] } && row.slice(*HistoryRecord::LINKS) == row["original"] &&
          row["origin"] == data["catalog"] && !row.key?("expires") && data.keys.sort == KEYS &&
          digest?(data["owner"]) && (peer.nil? ? data["target"].nil? : digest?(data["target"])) &&
          data["fields"].is_a?(String) && data["fields"].bytesize.between?(2, 200_000)
        raise Invalid, "Invalid native inbox archive"
      end
      fields = JSON.parse(data["fields"], max_nesting: 2, allow_duplicate_key: false)
      raise Invalid, "Invalid native inbox values" unless fields.is_a?(Hash)
      fields.transform_values! do |value|
        value.is_a?(String) ? Base64.strict_decode64(value).force_encoding(Encoding::UTF_8) : value
      end
      record = data.slice("engine", "catalog").merge("type" => "inbox_record", "fields" => fields,
        "kind" => peer.nil? ? "rule" : "buddy_request", "member" => row["member"], "origin_id" => row["id"])
      record["peer"] = peer unless peer.nil?
      InboxRecord.validate!(record)
    rescue JSON::ParserError, ArgumentError
      raise Invalid, "Unreadable native inbox archive"
    end

    def self.digest?(s) = s.is_a?(String) && /\A[a-f0-9]{64}\z/.match?(s)
  end
end
