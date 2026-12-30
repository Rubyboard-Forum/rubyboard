require "json"

module BoardMove
  # Inert stock SMF catalog rows. These preserve database definitions and
  # associations even if a file is absent, malformed or not configured.
  # The fields are never interpreted as paths, markup or native writes.
  module SmileyRecord
    ENGINES = %w[smf20 smf21].freeze
    KEYS = %w[catalog engine fields id kind type].freeze
    DEFINITION = %w[id_smiley code description smiley_row smiley_order hidden].freeze
    MAPPING = %w[id_smiley smiley_set filename].freeze
    SETTINGS = %w[smiley_enable smiley_sets_default smiley_sets_known smiley_sets_names].freeze
    KINDS = %w[definition mapping setting].freeze
    MAX_ROWS = 200_000
    MAX_BYTES = 64 * 1024 * 1024
    U16 = 0..65_535
    U8 = 0..255
    I16 = -32_768..32_767

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.all?(String) && row.keys.sort == KEYS && row["type"] == "smiley_record" &&
          ENGINES.include?(row["engine"]) && row["catalog"].is_a?(String) && /\A[a-f0-9]{32}\z/.match?(row["catalog"]) &&
          integer?(row["id"], 1..MAX_ROWS) && row["fields"].is_a?(Hash) && row["fields"].keys.all?(String)
        raise Invalid, "Invalid source smiley catalog record"
      end
      fields = row.fetch("fields")
      valid = case row["kind"]
      when "definition"
        keys = DEFINITION + (row["engine"] == "smf20" ? ["filename"] : [])
        fields.keys.sort == keys.sort && integer?(fields["id_smiley"], U16) && text?(fields["code"], 30) &&
          text?(fields["description"], 80) && integer?(fields["smiley_row"], U8) && integer?(fields["smiley_order"], U16) &&
          integer?(fields["hidden"], U8) && (!fields.key?("filename") || text?(fields["filename"], 48))
      when "mapping"
        row["engine"] == "smf21" && fields.keys.sort == MAPPING.sort && integer?(fields["id_smiley"], I16) &&
          text?(fields["smiley_set"], 48) && text?(fields["filename"], 48)
      when "setting"
        fields.keys.sort == %w[value variable] && SETTINGS.include?(fields["variable"]) &&
          utf8?(fields["value"]) && fields["value"].bytesize <= 65_535
      else
        false
      end
      raise Invalid, "Invalid source smiley catalog fields" unless valid
      row
    end

    # The source smiley_files primary key is composite, and historical
    # unsigned definitions can use zero. Per-kind positive ordinals preserve
    # every native key (including orphan or unusual keys) without collisions.
    # Validate catalog identity, native key uniqueness and stream boundaries
    # even when different kinds and catalogs are interleaved in a package.
    class Sequence
      def initialize
        @pending = KINDS.to_h { |kind| [kind, {}] }
        @next = KINDS.to_h { |kind| [kind, 1] }
        @previous = {}
        @rows = 0
        @bytes = 0
      end

      def accept(row)
        SmileyRecord.validate!(row)
        @catalog ||= row.fetch("catalog")
        @engine ||= row.fetch("engine")
        kind, id = row.values_at("kind", "id")
        unless row["catalog"] == @catalog && row["engine"] == @engine && id >= @next.fetch(kind) && !@pending.fetch(kind).key?(id)
          raise Invalid, "Inconsistent smiley catalog sequence"
        end
        @rows += 1
        @bytes += JSON.generate(row.fetch("fields")).bytesize
        if @rows > MAX_ROWS || @bytes > MAX_BYTES
          raise Invalid, "Smiley catalog exceeds its archive budget. Keep the complete native backup."
        end
        pending = @pending.fetch(kind)
        pending[id] = SmileyRecord.native_key(row)
        while pending.key?(@next.fetch(kind))
          key = pending.delete(@next.fetch(kind))
          if @previous.key?(kind) && (key <=> @previous.fetch(kind)) <= 0
            raise Invalid, "Repeated or out-of-order native smiley catalog key"
          end
          @previous[kind] = key
          @next[kind] += 1
        end
      end

      def finish!
        raise Invalid, "Incomplete smiley catalog sequence" unless @pending.values.all?(&:empty?)
        true
      end
    end

    def self.native_key(row)
      fields = row.fetch("fields")
      case row.fetch("kind")
      when "definition" then [fields.fetch("id_smiley")]
      when "mapping" then [fields.fetch("id_smiley"), fields.fetch("smiley_set").b]
      when "setting" then [fields.fetch("variable").b]
      end
    end

    def self.integer?(value, range) = value.is_a?(Integer) && range.cover?(value)
    def self.utf8?(text) = text.is_a?(String) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?)
    def self.text?(text, length) = utf8?(text) && text.bytesize <= length * 4 && text.length <= length
    private_class_method :integer?, :utf8?, :text?
  end
end
