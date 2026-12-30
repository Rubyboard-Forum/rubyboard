require "base64"
require "digest"
require "json"

module BoardMove
  # The native archive holds complete snapshots, independent of the destination's
  # installer data. Encode text separately to bound expansion of control bytes.
  class ProtectedCatalog
    attr_reader :type, :kind, :label, :validator, :sequence

    def initialize(type, table, label, validator, sequence: nil)
      @sequence = sequence
      @type, @table, @label, @validator = type, table, label, validator
      @kind = "#{type}_original"
    end

    def build(row, engine:, origin:, index:)
      validator.validate!(row)
      encoded = row.merge("fields" => row.fetch("fields").transform_values do |value|
        value.is_a?(String) ? Base64.strict_encode64(value) : value
      end)
      HistoryRecord.build({ "kind" => kind, "table" => @table, "id" => index, "time" => 0,
        "data" => { "record" => JSON.generate(encoded) } }, engine: engine, origin: origin)
    end

    def read(fields)
      data = fields["data"]
      unless fields["kind"] == kind && fields["table"] == @table && ENGINES.include?(fields["engine"]) &&
          fields["time"] == 0 && !fields.key?("expires") && fields["original"] == {} &&
          fields.slice(*HistoryRecord::LINKS).empty? && data.is_a?(Hash) && data.keys == ["record"] &&
          data["record"].is_a?(String) && data["record"].bytesize.between?(2, 200_000)
        raise Invalid, "Invalid protected #{label} record"
      end
      row = JSON.parse(data["record"], allow_duplicate_key: false, max_nesting: 3)
      raise Invalid, "Invalid protected #{label} fields" unless row.is_a?(Hash) && row["fields"].is_a?(Hash)
      row["fields"].transform_values! do |value|
        value.is_a?(String) ? Base64.strict_decode64(value).force_encoding(Encoding::UTF_8) : value
      end
      validator.validate!(row)
    rescue JSON::ParserError, ArgumentError
      raise Invalid, "Unreadable protected #{label} record"
    end
  end

  # Keep a digest per native key. The same number can identify both a
  # section and a document, or a holiday and an event.
  class CatalogIndex
    def initialize(codec)
      @codec = codec
      @catalogs = {}
      @sequences = {}
    end

    def add(row)
      if @codec.sequence
        sequence = @sequences[row.fetch("catalog")] ||= @codec.sequence.new
        sequence.accept(row)
      else
        @codec.validator.validate!(row)
      end
      rows = (@catalogs[row.fetch("catalog")] ||= {})
      key = row.values_at("kind", "id")
      raise Invalid, "Repeated #{@codec.label} catalog row" if rows.key?(key)
      canonical = row.except("catalog").merge("fields" => row.fetch("fields").sort.to_h).sort.to_h
      rows[key] = Digest::SHA256.digest(JSON.generate(canonical))
    end

    def hashes
      @sequences.each_value(&:finish!)
      @catalogs.transform_values do |rows|
        digest = Digest::SHA256.new
        rows.sort.each { |_, hash| digest.update(hash) }
        digest.hexdigest
      end
    end
  end
end
