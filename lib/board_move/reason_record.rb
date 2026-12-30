module BoardMove
  # Original reporting choices are inert catalog evidence. Keep untranslated
  # tokens, ordering, and native target flags without adopting enforcement.
  module ReasonRecord
    PHPBB = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    ENGINES = (PHPBB + %w[mybb18 rubyboard]).freeze
    KEYS = %w[catalog engine fields id kind type].freeze
    PHP_FIELDS = %w[reason_title reason_description reason_order].freeze
    MYBB_FIELDS = %w[title appliesto extra disporder].freeze
    LOCAL_FIELDS = %w[label position enabled require_details].freeze
    PART_FIELDS = %w[reason_id part text].freeze
    U16 = 0..65_535
    U32 = 0..4_294_967_295
    PART_BYTES = 128 * 1024
    MIN_FULL_PART = PART_BYTES - 3
    MAX_DESCRIPTION = 16_777_215
    MAX_PARTS = (MAX_DESCRIPTION + MIN_FULL_PART - 1) / MIN_FULL_PART
    PART_FACTOR = 256

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.all?(String) && row.keys.sort == KEYS && row["type"] == "reason_record" &&
          ENGINES.include?(row["engine"]) && text?(row["catalog"], 32) && /\A[0-9a-f]{32}\z/.match?(row["catalog"]) &&
          row["fields"].is_a?(Hash) && row["fields"].keys.all?(String)
        raise Invalid, "Invalid source reporting reason"
      end
      valid = if row["kind"] == "description"
        description_part?(row)
      elsif row["kind"] == "reason"
        reason?(row)
      end
      raise Invalid, "Invalid source reporting reason fields" unless valid
      row
    end

    def self.reason?(row)
      engine, id, fields = row.values_at("engine", "id", "fields")
      if engine == "mybb18"
        integer?(id, U32) && keys?(fields, MYBB_FIELDS) && %w[title appliesto].all? { |key| chars?(fields[key], 250) } &&
          integer?(fields["extra"], -128..127) && integer?(fields["disporder"], U16)
      elsif engine == "rubyboard"
        integer?(id, 1..(2**63 - 1)) && keys?(fields, LOCAL_FIELDS) && plain_label?(fields["label"]) &&
          integer?(fields["position"], U16) && %w[enabled require_details].all? { |key| integer?(fields[key], 0..1) }
      else
        return false unless integer?(id, U16) && chars?(fields["reason_title"], 255) && integer?(fields["reason_order"], U16)
        if keys?(fields, PHP_FIELDS)
          text?(fields["reason_description"], PART_BYTES)
        elsif keys?(fields, PHP_FIELDS + %w[description_parts description_bytes]) && fields["reason_description"] == ""
          count, size = fields.values_at("description_parts", "description_bytes")
          integer?(count, 2..MAX_PARTS) && integer?(size, (PART_BYTES + 1)..MAX_DESCRIPTION) &&
            count.between?((size + PART_BYTES - 1) / PART_BYTES, (size + MIN_FULL_PART - 1) / MIN_FULL_PART)
        else
          false
        end
      end
    end

    def self.description_part?(row)
      fields = row.fetch("fields")
      return false unless PHPBB.include?(row["engine"]) && keys?(fields, PART_FIELDS)
      parent, part, value = fields.values_at("reason_id", "part", "text")
      integer?(parent, U16) && integer?(part, 1..MAX_PARTS) && row["id"].is_a?(Integer) &&
        row["id"] == parent * PART_FACTOR + part && text?(value, PART_BYTES) && !value.empty?
    end

    # Independent of input order. Track only a per-description part bitset,
    # total byte count and short-part bitset, never the description contents.
    # A full native catalog may contain many maximum-sized descriptions.
    class Sequence
      def initialize
        @reasons = {}
        @chunks = {}
      end

      def accept(row)
        ReasonRecord.validate!(row)
        @catalog ||= row.fetch("catalog")
        @engine ||= row.fetch("engine")
        raise Invalid, "Inconsistent reporting reason catalog" unless row["catalog"] == @catalog && row["engine"] == @engine
        fields = row.fetch("fields")
        if row["kind"] == "reason"
          id = row.fetch("id")
          raise Invalid, "Repeated reporting reason" if @reasons.key?(id)
          @reasons[id] = fields.key?("description_parts") ? fields.values_at("description_parts", "description_bytes") : false
        else
          parent, part, text = fields.values_at("reason_id", "part", "text")
          state = (@chunks[parent] ||= { mask: 0, short: 0, bytes: 0 })
          bit = 1 << (part - 1)
          raise Invalid, "Repeated reporting reason description part" if (state[:mask] & bit).positive?
          state[:mask] |= bit
          state[:short] |= bit if text.bytesize < MIN_FULL_PART
          state[:bytes] += text.bytesize
          raise Invalid, "Oversized reporting reason description" if state[:bytes] > MAX_DESCRIPTION
        end
      end

      def finish!
        @chunks.each_key do |parent|
          raise Invalid, "Reporting reason description has no multipart parent" unless @reasons[parent]
        end
        @reasons.each do |parent, expected|
          next unless expected
          count, bytes = expected
          state = @chunks[parent]
          all = (1 << count) - 1
          final = 1 << (count - 1)
          unless state && state[:mask] == all && state[:bytes] == bytes && (state[:short] & ~final).zero?
            raise Invalid, "Incomplete reporting reason description"
          end
        end
        true
      end
    end

    def self.integer?(value, range) = value.is_a?(Integer) && range.cover?(value)
    def self.keys?(fields, expected) = fields.keys.sort == expected.sort
    def self.text?(value, bytes)
      value.is_a?(String) && value.bytesize <= bytes && value.valid_encoding? &&
        (value.encoding == Encoding::UTF_8 || value.ascii_only?)
    end
    def self.chars?(value, limit) = text?(value, limit * 4) && value.length <= limit
    def self.plain_label?(value)
      chars?(value, 100) && value.match?(/[^[:space:]]/) && !value.match?(/[<>[:cntrl:]\u2028\u2029]/)
    end
    private_class_method :reason?, :description_part?, :integer?, :keys?, :text?, :chars?, :plain_label?
  end
end
