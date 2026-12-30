module BoardMove
  # Daily SMF traffic and MyBB cumulative totals are different kinds of
  # evidence. Preserve their native widths and the original date/epoch key.
  module ActivityRecord
    ENGINES = %w[smf20 smf21 mybb18].freeze
    KEYS = %w[catalog engine fields id kind type].freeze
    DAILY = %w[date hits topics posts registers most_on].freeze
    TOTALS = %w[dateline numusers numthreads numposts].freeze
    U16 = 0..65_535
    U24 = 0..16_777_215
    U32 = 0..4_294_967_295
    MAX_ID = 2**63 - 1

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.all?(String) && row.keys.sort == KEYS && row["type"] == "activity_record" &&
          ENGINES.include?(row["engine"]) && text?(row["catalog"], 32) && /\A[0-9a-f]{32}\z/.match?(row["catalog"]) &&
          integer?(row["id"], 1..MAX_ID) && row["fields"].is_a?(Hash) && row["fields"].keys.all?(String)
        raise Invalid, "Invalid source activity record"
      end
      fields = row["fields"]
      valid = if row["engine"] == "mybb18"
        row["kind"] == "totals" && fields.keys.sort == TOTALS.sort && fields.values.all? { |value| integer?(value, U32) }
      else
        row["kind"] == "daily" && fields.keys.sort == DAILY.sort && raw_date?(fields["date"]) && integer?(fields["hits"], U24) &&
          %w[topics posts registers most_on].all? { |name| integer?(fields[name], U16) }
      end
      raise Invalid, "Invalid source activity fields" unless valid
      row
    end

    # Packages can interleave catalogs and rows. Once a gap fills, verify
    # chronological order by ordinal and discard the consumed key.
    class Sequence
      def initialize
        @pending = {}
        @next_id = 1
      end

      def accept(row)
        ActivityRecord.validate!(row)
        @catalog ||= row.fetch("catalog")
        @engine ||= row.fetch("engine")
        id = row.fetch("id")
        unless row["catalog"] == @catalog && row["engine"] == @engine && id >= @next_id && !@pending.key?(id)
          raise Invalid, "Invalid activity catalog sequence"
        end
        @pending[id] = ActivityRecord.native_key(row)
        while @pending.key?(@next_id)
          key = @pending.delete(@next_id)
          raise Invalid, "Activity catalog dates are not strictly ascending" if @previous && key <= @previous
          @previous = key
          @next_id += 1
        end
      end

      def finish!
        raise Invalid, "Incomplete activity catalog sequence" unless @pending.empty?
        true
      end
    end

    def self.native_key(row) = row.fetch("fields").fetch(row["engine"] == "mybb18" ? "dateline" : "date")

    def self.raw_date?(value) = text?(value, 10) && /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.match?(value)
    def self.integer?(value, range) = value.is_a?(Integer) && range.cover?(value)
    def self.text?(value, bytes)
      value.is_a?(String) && value.bytesize == bytes && value.valid_encoding? &&
        (value.encoding == Encoding::UTF_8 || value.ascii_only?)
    end
    private_class_method :integer?, :text?
  end
end
