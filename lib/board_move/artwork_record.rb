require "set"

module BoardMove
  module ArtworkRecord
    FIELDS = %w[kind id label codes position visible forum row popup smiley_set].freeze
    KINDS = %w[smiley icon].freeze
    MAX_BYTES = 256 * 1024
    MAX_ITEMS = 4096
    MAX_TOTAL = 64 * 1024 * 1024

    def self.validate!(row)
      codes = row["codes"]
      if KINDS.include?(row["kind"]) && id?(row["id"]) && text?(row["label"]) && row["label"].size <= 255 &&
          codes.is_a?(Array) && codes.size <= 32 && codes.uniq == codes && codes.empty? == (row["kind"] == "icon") &&
          codes.all? { |s| text?(s) && s.bytesize.between?(1, 96) && !s.match?(/[[:space:]]/) } &&
          (!row.key?("popup") || (row["kind"] == "smiley" && row["visible"] && row["popup"] == true)) &&
          (!row.key?("smiley_set") || (row["kind"] == "smiley" && set?(row["smiley_set"]))) &&
          [true, false].include?(row["visible"]) && (row["forum"].eql?(0) || id?(row["forum"])) &&
          %w[row position].all? { |key| row[key].is_a?(Integer) && row[key].between?(0, 2**32 - 1) }
        return row.slice(*FIELDS)
      end
      raise Invalid, "Invalid smiley or icon definition"
    end

    def self.set?(s) = s.is_a?(String) && /\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/.match?(s)

    def self.variant!(row)
      raise Invalid, "Invalid smiley variant" unless id?(row["smiley"]) && set?(row["smiley_set"])
      row.values_at("smiley", "smiley_set")
    end

    def self.link!(row)
      kind, target, icon = row.values_at("kind", "target", "icon")
      raise Invalid, "Invalid icon link" unless %w[post topic].include?(kind) && id?(target) && id?(icon)
      [kind, target, icon]
    end

    def self.text?(s) = s.is_a?(String) && s.valid_encoding? && !s.match?(/[[:cntrl:]]/)
    def self.id?(n) = n.is_a?(Integer) && n.between?(1, 2**63 - 1)

    class Budget
      def initialize
        @ids = Set.new
        @total = 0
      end

      def accept!(fields, bytes)
        @total += bytes.bytesize
        raise Invalid, "Repeated artwork" unless @ids.add?(fields["type"] == "artwork_variant" ? ArtworkRecord.variant!(fields) : fields.values_at("kind", "id"))
        if @ids.size > MAX_ITEMS || @total > MAX_TOTAL
          raise Invalid, "Artwork exceeds 4096 definitions or 64 MiB. Split this move or keep the source backup."
        end
      end
    end
  end
end
