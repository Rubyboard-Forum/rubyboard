require "base64"
require_relative "file_downloads"
require "digest"
require "json"
require "set"
require_relative "mail_file"

module BoardMove
  # The native history store seals these records. Keep each part below the
  # history envelope limit and bind it to one exact historical attachment.
  module ProtectedMailFile
    HEAD = "mail_file_head"
    PART = "mail_file_part"
    MAX_BYTES = 16 * 1024 * 1024
    MAX_BINDING = 180 * 1024
    PART_BYTES = 384 * 1024 # 512 KiB after Base64
    MAX_PARTS = MAX_BYTES.ceildiv(PART_BYTES)
    ROW_FIELDS = %w[engine origin table kind id member original time expires data].freeze
    HEAD_FIELDS = %w[name comment time binding mail released size sha256 parts].freeze
    PART_FIELDS = %w[head index payload].freeze
    SUBJECT = %w[engine origin id member expires].freeze

    def self.each_record(file, bytes:, binding:, engine:, origin:, sender:, expires:)
      unless block_given?
        return enum_for(__method__, file, bytes: bytes, binding: binding, engine: engine,
          origin: origin, sender: sender, expires: expires)
      end
      require_relative "history_record" unless defined?(HistoryRecord)
      unless file.is_a?(Hash) && file.fetch("type", "mail_file") == "mail_file" &&
          bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_BYTES)
        raise Invalid, "Invalid private attachment or size"
      end
      MailFile.validate!(file)
      unless text?(origin, 32) && header_text?(file, binding)
        raise Invalid, "Invalid private attachment metadata"
      end
      digest = Digest::SHA256.hexdigest(bytes)
      raise Invalid, "Private attachment checksum mismatch" unless file.fetch("file", digest) == digest

      base = { "table" => "mail_files", "id" => file["id"], "member" => sender, "time" => 0, "expires" => expires }
      data = { "name" => file["name"], "comment" => file["comment"], "time" => file["time"],
        "binding" => binding, "mail" => file["mail"], "released" => false, "size" => bytes.bytesize,
        "sha256" => digest, "parts" => bytes.bytesize.ceildiv(PART_BYTES) }
      data.merge!(file.slice("downloads"))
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

    def self.each_file(records)
      return enum_for(__method__, records) unless block_given?
      verifier = Verifier.new(collect: true)
      records.each do |row|
        file = verifier.accept(row)
        yield(*file) if file
      end
      verifier.finish!
    end

    # Feed the entire native history stream here, including other kinds.
    # Only each_file asks for a byte buffer. Verification and pruning need
    # a running digest, a header, and the set of already seen file IDs.
    class Verifier
      include ProtectedMailFile

      def initialize(collect: false)
        @collect = collect
        @seen = Set.new
      end

      def accept(row)
        raise Invalid, "Invalid native history row" unless row.is_a?(Hash)
        unless [HEAD, PART].include?(row["kind"])
          raise Invalid, "Interrupted private attachment" if @head || @collect
          return
        end
        chunk = check_record(row)
        data = row.fetch("data")
        if row["kind"] == HEAD
          if @head || !@seen.add?(row.values_at("origin", "id"))
            raise Invalid, "Repeated or interrupted private attachment"
          end
          @head = row
          @identity = header_digest(row)
          @digest = Digest::SHA256.new
          @bytes = String.new(capacity: data.fetch("size"), encoding: Encoding::BINARY) if @collect
          @index = 0
          return
        end
        unless @head && row.values_at(*SUBJECT) == @head.values_at(*SUBJECT) &&
            data["head"] == @identity && data["index"] == @index
          raise Invalid, "Misplaced private attachment part"
        end
        meta = @head.fetch("data")
        unless chunk.bytesize == [PART_BYTES, meta["size"] - @index * PART_BYTES].min
          raise Invalid, "Invalid private attachment part size"
        end
        @digest.update(chunk)
        @bytes << chunk if @collect
        @index += 1
        return unless @index == meta["parts"]
        unless @digest.hexdigest == meta["sha256"]
          raise Invalid, "Private attachment checksum mismatch"
        end
        result = [@head, @bytes] if @collect
        @head = @bytes = nil
        result
      end

      def finish!
        raise Invalid, "Incomplete private attachment" if @head
        true
      end
    end

    module_function

    # The field order is independent of the order in decoded JSON objects.
    def header_digest(row)
      data = row.fetch("data")
      fields = FileDownloads.header_fields(data, HEAD_FIELDS)
      Digest::SHA256.hexdigest(JSON.generate([row.values_at(*SUBJECT), data.values_at(*fields)]))
    end

    def check_record(row)
      unless fields?(row, ROW_FIELDS) && ENGINES.include?(row["engine"]) &&
          text?(row["origin"], 32) && /\A[a-f0-9]{32}\z/.match?(row["origin"]) &&
          row["table"] == "mail_files" && row["time"].eql?(0) &&
          row["expires"].is_a?(Integer) && row["expires"].between?(1, 2**32 - 1) &&
          [row["member"], row["id"]].all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) } &&
          row["original"].eql?({ "member" => row["member"] })
        raise Invalid, "Invalid protected attachment reference"
      end
      data = row["data"]
      case row["kind"]
      when HEAD
        unless fields?(data, FileDownloads.header_fields(data, HEAD_FIELDS)) && data["released"] == false &&
            header_text?(data, data["binding"]) && digest?(data["sha256"]) &&
            data["size"].is_a?(Integer) && data["size"].between?(1, MAX_BYTES) &&
            data["parts"].eql?(data["size"].ceildiv(PART_BYTES))
          raise Invalid, "Invalid protected attachment header"
        end
        MailFile.validate!(data.merge("id" => row["id"]))
        raise Invalid, "Oversized protected attachment header" if JSON.generate(row).bytesize > 600 * 1024
        nil
      when PART
        unless fields?(data, PART_FIELDS) && digest?(data["head"]) && data["index"].is_a?(Integer) &&
            data["index"].between?(0, MAX_PARTS - 1) && data["payload"].is_a?(String) &&
            data["payload"].bytesize.between?(4, PART_BYTES / 3 * 4) && data["payload"].ascii_only?
          raise Invalid, "Invalid protected attachment part"
        end
        Base64.strict_decode64(data["payload"])
      else
        raise Invalid, "Unexpected protected attachment kind"
      end
    rescue ArgumentError
      raise Invalid, "Invalid protected attachment encoding"
    end

    def fields?(hash, keys)
      hash.is_a?(Hash) && hash.size == keys.size && (hash.keys - keys).empty?
    end

    def text?(string, limit)
      string.is_a?(String) && string.bytesize <= limit && (string.encoding == Encoding::UTF_8 || string.ascii_only?) &&
        string.valid_encoding? && !string.include?("\0")
    end

    def header_text?(data, binding)
      text?(data["name"], 1024) && (data["comment"].nil? || text?(data["comment"], 65_535)) &&
        text?(binding, MAX_BINDING) && !binding.empty?
    end

    def digest?(string)
      text?(string, 64) && /\A[a-f0-9]{64}\z/.match?(string)
    end

    private_class_method :header_digest, :check_record, :fields?, :text?, :header_text?, :digest?
  end
end
