require "base64"
require_relative "file_downloads"
require_relative "source_file"
require "digest"
require "json"
require "set"
require_relative "protected_mail_file"

module BoardMove
  # A held attachment may travel through native history, independently of
  # the public attachment table. Every return requires a new file review.
  module ProtectedPostFile
    HEAD = "post_file_head"
    PART = "post_file_part"
    MAX_BYTES = ProtectedMailFile::MAX_BYTES
    PART_BYTES = ProtectedMailFile::PART_BYTES
    MAX_PARTS = MAX_BYTES.ceildiv(PART_BYTES)
    # Each allowed UTF-8 byte could be represented as a six-byte JSON escape.
    MAX_SOURCE_FILE_JSON = (8192 + 65_535) * 6 + 256
    FILE_FIELDS = %w[type id name post file released].freeze
    ROW_FIELDS = %w[engine origin table kind id post original time data].freeze
    HEAD_FIELDS = %w[binding name released size sha256 parts].freeze
    PART_FIELDS = %w[head index payload].freeze
    SUBJECT = %w[engine origin id post].freeze

    def self.each_record(file, bytes:, binding:, engine:, origin:, post:)
      unless block_given?
        return enum_for(__method__, file, bytes: bytes, binding: binding, engine: engine, origin: origin, post: post)
      end
      require_relative "history_record" unless defined?(HistoryRecord)
      unless fields?(file, SourceFile.header_fields(file, FileDownloads.header_fields(file, FILE_FIELDS))) && file["type"] == "attachment" && id?(file["id"]) && id?(file["post"]) &&
          name?(file["name"]) && [true, false].include?(file["released"]) && id?(post) &&
          ENGINES.include?(engine) && hex?(origin, 32) && hex?(binding, 64) &&
          bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_BYTES)
        raise Invalid, "Invalid held attachment or binding"
      end
      digest = Digest::SHA256.hexdigest(bytes)
      raise Invalid, "Held attachment checksum mismatch" unless file["file"] == digest

      base = { "table" => "post_files", "id" => file["id"], "post" => post, "time" => 0 }
      data = { "binding" => binding, "name" => file["name"], "released" => false, "size" => bytes.bytesize,
        "sha256" => digest, "parts" => bytes.bytesize.ceildiv(PART_BYTES) }
      data.merge!(file.slice("downloads"))
      original = SourceFile.read(file)
      data["source_file"] = JSON.generate(original.sort.to_h) if original
      head = HistoryRecord.build(base.merge("kind" => HEAD, "data" => data), engine: engine, origin: origin)
      identity = header_digest(head)
      yield head
      data.fetch("parts").times do |index|
        payload = Base64.strict_encode64(bytes.byteslice(index * PART_BYTES, PART_BYTES))
        part = { "head" => identity, "index" => index, "payload" => payload }
        yield HistoryRecord.build(base.merge("kind" => PART, "data" => part), engine: engine, origin: origin)
      end
      nil
    end

    def self.validate!(row)
      check_record(row)
      row
    end

    # HistoryRecord permits only scalar data fields. Keep source metadata
    # as a strictly decoded private JSON string inside the signed header.
    def self.source_file(data)
      return unless data.key?("source_file")
      encoded = data["source_file"]
      unless encoded.is_a?(String) && encoded.bytesize.between?(2, MAX_SOURCE_FILE_JSON) && encoded.valid_encoding? &&
          (encoded.encoding == Encoding::UTF_8 || encoded.ascii_only?)
        raise Invalid, "Invalid held attachment source metadata"
      end
      SourceFile.validate!(JSON.parse(encoded, max_nesting: 2, allow_duplicate_key: false))
    rescue JSON::ParserError
      raise Invalid, "Invalid held attachment source metadata"
    end

    def self.each_file(records)
      return enum_for(__method__, records) unless block_given?
      verifier = Verifier.new(collect: true)
      records.each do |row|
        file = verifier.accept(row)
        yield(*file) if file
      end
      verifier.finish!
    end

    # Native stores check the full stream without loading whole attachments.
    # The recovery path accumulates at most one attachment at a time.
    class Verifier
      include ProtectedPostFile

      def initialize(engine: nil, collect: false)
        @engine, @collect = engine, collect
        @seen = Set.new
      end

      def accept(row)
        raise Invalid, "Invalid native history row" unless row.is_a?(Hash)
        unless [HEAD, PART].include?(row["kind"])
          raise Invalid, "Interrupted held attachment" if @head || @collect
          return
        end
        raise Invalid, "Wrong held attachment source" if @engine && row["engine"] != @engine

        chunk = check_record(row)
        data = row.fetch("data")
        if row["kind"] == HEAD
          if @head || !@seen.add?(row.values_at("origin", "id"))
            raise Invalid, "Repeated or interrupted held attachment"
          end
          @head, @identity = row, header_digest(row)
          @index, @digest = 0, Digest::SHA256.new
          @bytes = String.new(capacity: data.fetch("size"), encoding: Encoding::BINARY) if @collect
          return
        end
        unless @head && row.values_at(*SUBJECT) == @head.values_at(*SUBJECT) &&
            data["head"] == @identity && data["index"] == @index
          raise Invalid, "Misplaced held attachment part"
        end
        meta = @head.fetch("data")
        unless chunk.bytesize == [PART_BYTES, meta["size"] - @index * PART_BYTES].min
          raise Invalid, "Wrong held attachment part size"
        end
        @digest.update(chunk)
        @bytes << chunk if @collect
        @index += 1
        return unless @index == meta["parts"]

        raise Invalid, "Held attachment checksum mismatch" unless @digest.hexdigest == meta["sha256"]
        result = [@head, @bytes] if @collect
        @head = @bytes = nil
        result
      end

      def finish!
        raise Invalid, "Incomplete held attachment" if @head
        true
      end
    end

    module_function

    def header_digest(row)
      data = row.fetch("data")
      fields = header_fields(data)
      Digest::SHA256.hexdigest(JSON.generate([row.values_at(*SUBJECT), data.values_at(*fields)]))
    end

    def check_record(row)
      unless fields?(row, ROW_FIELDS) && ENGINES.include?(row["engine"]) && hex?(row["origin"], 32) &&
          row["table"] == "post_files" && row["time"].eql?(0) && id?(row["id"]) && id?(row["post"]) &&
          row["original"].eql?({ "post" => row["post"] })
        raise Invalid, "Invalid held attachment reference"
      end
      data = row["data"]
      case row["kind"]
      when HEAD
        unless fields?(data, header_fields(data)) && name?(data["name"]) && data["released"] == false &&
            hex?(data["binding"], 64) && hex?(data["sha256"], 64) && data["size"].is_a?(Integer) &&
            data["size"].between?(1, MAX_BYTES) && data["parts"].eql?(data["size"].ceildiv(PART_BYTES))
          raise Invalid, "Invalid held attachment header"
        end
        nil
      when PART
        unless fields?(data, PART_FIELDS) && hex?(data["head"], 64) && data["index"].is_a?(Integer) &&
            data["index"].between?(0, MAX_PARTS - 1) && data["payload"].is_a?(String) &&
            data["payload"].bytesize.between?(4, PART_BYTES / 3 * 4) && data["payload"].ascii_only?
          raise Invalid, "Invalid held attachment part"
        end
        Base64.strict_decode64(data["payload"])
      else
        raise Invalid, "Unexpected held attachment kind"
      end
    rescue ArgumentError
      raise Invalid, "Invalid held attachment encoding"
    end

    def header_fields(data)
      fields = FileDownloads.header_fields(data, HEAD_FIELDS)
      return fields unless data.is_a?(Hash) && data.key?("source_file")
      ProtectedPostFile.source_file(data)
      fields + ["source_file"]
    end

    def fields?(hash, keys)
      hash.is_a?(Hash) && hash.size == keys.size && (hash.keys - keys).empty?
    end

    def id?(value)
      value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    end

    def name?(value)
      value.is_a?(String) && value.bytesize.between?(1, 1024) && value.valid_encoding? &&
        (value.encoding == Encoding::UTF_8 || value.ascii_only?) && !value.include?("\0")
    end

    def hex?(value, length)
      value.is_a?(String) && value.bytesize == length && value.ascii_only? && /\A[0-9a-f]+\z/.match?(value)
    end

    private_class_method :header_digest, :check_record, :header_fields, :fields?, :id?, :name?, :hex?
  end
end
