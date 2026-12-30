require "base64"
require "json"
require "securerandom"
require "set"
require_relative "access_record"

module BoardMove
  # The history layer authenticates and seals each chunk. Original IDs,
  # including those inside data, stay inert and never become history links.
  module AccessSnapshot
    KIND = "access_snapshot".freeze
    TABLE = KIND
    PART_BYTES = 240 * 1024
    MAX_LINE = 1024 * 1024 # Same limit as Package, which loads HistoryRecord.
    MAX_ID = 2**63 - 1
    ROW_KEYS = %w[kind table origin engine id time original data].freeze
    DATA_KEYS = %w[approval count parts payload].freeze

    def self.each_record(rows, engine:, approval:)
      return enum_for(__method__, rows, engine: engine, approval: approval) unless block_given?
      require_relative "history_record" unless defined?(HistoryRecord)
      unless rows.is_a?(Array) && engine?(engine) && hex?(approval, 64)
        raise Invalid, "Invalid access snapshot source"
      end
      return if rows.empty?

      # Measure before emitting anything. A single access row can span
      # several chunks, including a split through a UTF-8 character.
      size = rows.sum { |row| line(row).bytesize }
      parts = size.ceildiv(PART_BYTES)
      header = { "approval" => approval.dup.freeze, "count" => rows.size, "parts" => parts }
      origin = SecureRandom.hex(16).freeze
      seq = 0
      buffer = +"".b
      emit = lambda do
        seq += 1
        data = header.merge("payload" => Base64.strict_encode64(buffer))
        fields = { "kind" => KIND, "table" => TABLE, "id" => seq, "time" => 0, "data" => data }
        yield HistoryRecord.build(fields, engine: engine, origin: origin)
        buffer.clear
      end
      rows.each do |row|
        bytes = line(row)
        offset = 0
        while offset < bytes.bytesize
          segment = bytes.byteslice(offset, PART_BYTES - buffer.bytesize)
          buffer << segment.b
          offset += segment.bytesize
          emit.call if buffer.bytesize == PART_BYTES
        end
      end
      emit.call unless buffer.empty?
      raise Invalid, "Access snapshot changed" unless seq == parts
      nil
    end

    def self.validate!(history)
      decode(history)
      history
    end

    def self.decode(history)
      unless history.is_a?(Hash) && history.size == ROW_KEYS.size && (history.keys - ROW_KEYS).empty? &&
          history["kind"] == KIND && history["table"] == TABLE && history["original"] == {} &&
          history["time"].eql?(0) && engine?(history["engine"]) && hex?(history["origin"], 32)
        raise Invalid, "Invalid access snapshot header"
      end
      data = history["data"]
      unless data.is_a?(Hash) && data.size == DATA_KEYS.size && (data.keys - DATA_KEYS).empty? &&
          hex?(data["approval"], 64)
        raise Invalid, "Invalid access snapshot metadata"
      end
      count, parts, payload = data.values_at("count", "parts", "payload")
      id = history["id"]
      unless count.is_a?(Integer) && count.between?(1, MAX_ID) && parts.is_a?(Integer) &&
          parts.between?(1, MAX_ID) && parts <= (count * MAX_LINE).ceildiv(PART_BYTES) &&
          count <= parts * PART_BYTES && id.is_a?(Integer) && id.between?(1, parts) &&
          payload.is_a?(String) && payload.bytesize.between?(4, PART_BYTES / 3 * 4) && payload.ascii_only?
        raise Invalid, "Invalid access snapshot bounds"
      end
      bytes = Base64.strict_decode64(payload)
      unless bytes.bytesize.between?(id == parts ? 1 : PART_BYTES, PART_BYTES) && (id < parts || bytes.end_with?("\n"))
        raise Invalid, "Invalid access snapshot part length"
      end
      bytes
    rescue ArgumentError
      raise Invalid, "Invalid access snapshot encoding", cause: nil
    end

    def self.check_access!(row)
      raise Invalid, "Invalid access snapshot row" unless row.is_a?(Hash) && json_value?(row, 0)
      AccessRecord.validate!(row)
    end

    # JSON.generate would silently stringify non-JSON values and symbol
    # keys. Only accept shapes a private package can actually read back.
    def self.json_value?(value, depth)
      case value
      when Hash
        depth < 5 && value.all? { |key, entry| key.is_a?(String) && json_value?(key, depth) && json_value?(entry, depth + 1) }
      when Array
        depth < 5 && value.all? { |item| json_value?(item, depth + 1) }
      when String
        value.bytesize <= MAX_LINE && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?)
      when Float then value.finite?
      when Integer, true, false, nil then true
      else false
      end
    end

    def self.line(row)
      check_access!(row)
      text = JSON.generate(row, max_nesting: 5) << "\n"
      raise Invalid, "Oversized access snapshot row" if text.bytesize > MAX_LINE
      text
    rescue JSON::JSONError, EncodingError
      raise Invalid, "Invalid access snapshot row encoding", cause: nil
    end

    def self.engine?(value) = value == "rubyboard" || ENGINES.include?(value)
    def self.hex?(value, size) = value.is_a?(String) && value.bytesize == size && value.ascii_only? && /\A[a-f0-9]+\z/.match?(value)
    private_class_method :line, :engine?, :hex?, :json_value?

    class Verifier
      def initialize(&consumer)
        @consumer = consumer
        @origins = Set.new
        @pending = +"".b
      end

      def accept(history)
        raise Invalid, "Invalid access snapshot history" unless history.is_a?(Hash)
        unless history["kind"] == KIND
          raise Invalid, "Interrupted access snapshot" if @header
          return
        end
        bytes = AccessSnapshot.decode(history)
        data = history.fetch("data")
        header = history.values_at("origin", "engine") + data.values_at("approval", "count", "parts")
        unless @header
          raise Invalid, "Repeated access snapshot" unless @origins.add?(history["origin"])
          @header = header.map { |value| value.is_a?(String) ? value.dup.freeze : value }
          @next = 1
          @remaining = data.fetch("count")
        end
        raise Invalid, "Misplaced access snapshot part" unless history["id"] == @next && @header == header
        bytes.each_line do |fragment|
          @pending << fragment
          raise Invalid, "Oversized access snapshot row" if @pending.bytesize > MAX_LINE
          next unless @pending.end_with?("\n")
          raise Invalid, "Too many access snapshot rows" unless @remaining.positive?
          record = parse(@pending)
          @pending.clear
          @remaining -= 1
          @consumer&.call(history, record)
        end
        if @next == data["parts"]
          raise Invalid, "Incomplete access snapshot rows" unless @pending.empty? && @remaining.zero?
          @header = nil
        end
        @next += 1
        nil
      end

      def finish!
        raise Invalid, "Incomplete access snapshot" if @header
        nil
      end

      private

      def parse(bytes)
        text = bytes.dup.force_encoding(Encoding::UTF_8)
        raise Invalid, "Invalid access snapshot text" unless text.valid_encoding?
        record = JSON.parse(text, max_nesting: 5, allow_duplicate_key: false)
        AccessSnapshot.check_access!(record)
      rescue JSON::JSONError, EncodingError
        raise Invalid, "Invalid access snapshot JSON", cause: nil
      end
    end
  end
end
