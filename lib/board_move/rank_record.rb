require "set"

module BoardMove
  module RankRecord
    LIMIT = 100_000
    FIELDS = %w[id label minimum stars image].freeze
    IMAGE = %r{\A(?:\{theme\}/)?(?:[A-Za-z0-9_-][A-Za-z0-9_ .-]*/)*[A-Za-z0-9_-][A-Za-z0-9_ .-]*\.(?:gif|png|jpe?g|webp|svg)\z}i

    def self.validate!(row)
      raise Invalid, "Invalid rank definition" unless row.is_a?(Hash)
      id, label, minimum, stars, image = row.values_at(*FIELDS)
      unless id?(id) && label.is_a?(String) && label.valid_encoding? && label.length.between?(1, 255) &&
          !label.strip.empty? && !label.match?(/[<>[:cntrl:]]/) && row.key?("minimum") &&
          (minimum.nil? || (minimum.is_a?(Integer) && minimum.between?(0, 2**31 - 1))) &&
          stars.is_a?(Integer) && stars.between?(0, 255) && image.is_a?(String) && image.ascii_only? &&
          (image.empty? || (image.bytesize <= 255 && !image.include?("..") && IMAGE.match?(image)))
        raise Invalid, "Invalid rank definition"
      end
      FIELDS.zip([id, label, minimum, stars, image]).to_h
    end

    def self.assignment!(row)
      member, rank = row.values_at("member", "rank")
      raise Invalid, "Invalid rank assignment" unless id?(member) && id?(rank)
      [member, rank]
    end

    def self.id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)

    class Catalog
      attr_reader :definitions, :holders

      def initialize
        @definitions = {}
        @holders = {}
      end

      def add(row)
        fields = RankRecord.validate!(row)
        id = fields.fetch("id")
        raise Invalid, "Duplicate rank" if definitions.key?(id)
        raise Invalid, "Too many rank definitions" if definitions.size >= LIMIT
        definitions[id] = fields
      end

      def assign(member, rank)
        unless RankRecord.id?(member) && RankRecord.id?(rank) && definitions.key?(rank) &&
            definitions[rank]["minimum"].nil? && !holders.key?(member)
          raise Invalid, "Rank assignment must refer to one member and a special rank"
        end
        holders[member] = rank
      end

      def write(package)
        definitions.each_value { |fields| package.add("rank", **fields) }
        holders.each { |member, rank| package.add("rank_holder", member: member, rank: rank) }
      end
    end
  end
end
