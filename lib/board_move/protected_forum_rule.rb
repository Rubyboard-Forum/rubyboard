require "base64"
require "json"
require_relative "forum_rule_record"

module BoardMove
  # The native rule renderer cannot safely reproduce every original. Keep
  # the transfer record in authenticated history alongside the fingerprint
  # of the actual fields written to this particular native forum.
  module ProtectedForumRule
    CONTENT_FIELDS = { "original" => %w[forum_rules rules], "presentation" => ["body"], "prepared" => ["body"] }.freeze

    def self.build(row, engine:, signature:, origin:, index:)
      ForumRuleRecord.validate!(row)
      fields = { "kind" => "forum_rule_original", "table" => "forum_rules", "id" => index,
        "time" => Time.now.to_i, "data" => { "signature" => signature, "record" => encode(row) } }
      fields["forum"] = row["forum"] if row["forum"].positive?
      HistoryRecord.build(fields, engine: engine, origin: origin)
    end

    def self.read(fields)
      data = fields["data"]
      unless ENGINES.include?(fields["engine"]) && fields["table"] == "forum_rules" &&
          !fields.key?("expires") && data.keys.sort == %w[record signature] &&
          data["signature"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(data["signature"]) &&
          data["record"].is_a?(String) && data["record"].bytesize.between?(2, 500_000)
        raise Invalid, "Invalid native forum rules envelope"
      end
      row = JSON.parse(data["record"], allow_duplicate_key: false, max_nesting: 3)
      transform_text(row) { |value| Base64.strict_decode64(value).force_encoding(Encoding::UTF_8) }
      ForumRuleRecord.validate!(row)
      links = row["forum"].positive? ? { "forum" => row["forum"] } : {}
      unless fields["original"] == links && fields.slice(*HistoryRecord::LINKS) == links
        raise Invalid, "Native forum rules refer to a different forum"
      end
      row
    rescue JSON::ParserError, ArgumentError
      raise Invalid, "Unreadable protected forum rules"
    end

    # Limit expansion when storing three complete bodies inside nested JSON.
    def self.encode(row)
      copy = row.transform_values { |value| value.is_a?(Hash) ? value.dup : value }
      transform_text(copy) { |value| Base64.strict_encode64(value) }
      JSON.generate(copy)
    end

    def self.transform_text(row)
      raise Invalid, "Invalid forum rules record" unless row.is_a?(Hash)
      CONTENT_FIELDS.each do |section, keys|
        fields = row[section]
        next unless fields.is_a?(Hash)
        keys.each do |key|
          next unless fields.key?(key)
          raise Invalid, "Expected forum rules text" unless fields[key].is_a?(String)
          fields[key] = yield fields[key]
        end
      end
    end
    private_class_method :encode, :transform_text
  end
end
