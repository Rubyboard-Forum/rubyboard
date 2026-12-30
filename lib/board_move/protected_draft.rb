require "base64"
require "digest"
require "json"
require "set"
require_relative "post_draft"
require_relative "mail_draft"
require_relative "protected_mail_file"

module BoardMove
  # Drafts and their private uploads can travel through native history even
  # when the engine cannot store them. Each bounded record is separately sealed.
  module ProtectedDraft
    TABLES = { "draft" => "draft_original", "mail_draft" => "mail_draft", "draft_file" => "draft_upload" }.freeze
    HEADS = TABLES.values.map { |table| "#{table}_head" }.freeze
    PARTS = TABLES.values.map { |table| "#{table}_part" }.freeze
    KINDS = (HEADS + PARTS).freeze
    MAX_BYTES = ProtectedMailFile::MAX_BYTES
    MAX_JSON_BYTES = 4 * 1024 * 1024 # Valid draft text can expand sixfold in JSON.
    PART_BYTES = ProtectedMailFile::PART_BYTES
    MAX_PARTS = MAX_BYTES.ceildiv(PART_BYTES)
    ROW_FIELDS = %w[engine origin table kind id member original time data].freeze
    ADDRESS_FIELDS = %w[type id member time imported_until to bcc reply native_draft_digest].freeze
    HEAD_FIELDS = %w[signature size parts sha256].freeze
    UPLOAD_FIELDS = %w[draft name released].freeze
    FILE_FIELDS = %w[type id draft name time released].freeze
    PART_FIELDS = %w[head index payload].freeze
    SUBJECT = %w[engine origin table id member time expires].freeze

    def self.each_record(engine:, origin:, row:, signature:, bytes: nil, member:, expires: nil, reply_signature: nil)
      unless block_given?
        return enum_for(__method__, engine: engine, origin: origin, row: row, signature: signature, bytes: bytes,
          member: member, expires: expires, reply_signature: reply_signature)
      end
      require_relative "history_record" unless defined?(HistoryRecord)
      unless row.is_a?(Hash) && TABLES.key?(row["type"]) && ENGINES.include?(engine) && hex?(origin, 32) &&
          hex?(signature, 64) && id?(member) && id?(row["id"]) && timestamp?(row["time"]) &&
          expiry?(row["type"], row["time"], expires) &&
          (reply_signature.nil? || (row["type"] == "mail_draft" && row["reply"] && hex?(reply_signature, 64)))
        raise Invalid, "Invalid protected draft identity or date"
      end
      table = TABLES.fetch(row["type"])
      base = { "table" => table, "id" => row["id"], "member" => member, "time" => row["time"] }
      base["expires"] = expires unless expires.nil?
      data = { "signature" => signature }
      if row["type"] == "draft_file"
        PostDraft.validate_file!(row)
        unless utf8?(row["name"]) && bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_BYTES)
          raise Invalid, "Invalid protected draft upload"
        end
        payload = bytes
        data.merge!(row.slice(*UPLOAD_FIELDS, "downloads"))
      else
        raise Invalid, "Unexpected protected draft bytes" unless bytes.nil?
        validate_draft!(row, base.merge("engine" => engine), reply_signature: reply_signature)
        payload = JSON.generate(row)
        raise Invalid, "Oversized protected draft" if payload.bytesize > MAX_JSON_BYTES
        data["reply_signature"] = reply_signature if reply_signature
      end
      digest = Digest::SHA256.hexdigest(payload)
      if row["type"] == "draft_file" && row.key?("file") && row["file"] != digest
        raise Invalid, "Protected draft upload checksum mismatch"
      end
      data.merge!("size" => payload.bytesize, "parts" => payload.bytesize.ceildiv(PART_BYTES), "sha256" => digest)
      head = HistoryRecord.build(base.merge("kind" => "#{table}_head", "data" => data), engine: engine, origin: origin)
      identity = header_digest(head)
      yield head
      data.fetch("parts").times do |index|
        part = { "head" => identity, "index" => index,
          "payload" => Base64.strict_encode64(payload.byteslice(index * PART_BYTES, PART_BYTES)) }
        yield HistoryRecord.build(base.merge("kind" => "#{table}_part", "data" => part), engine: engine, origin: origin)
      end
      nil
    rescue JSON::GeneratorError, EncodingError, ArgumentError
      raise Invalid, "Invalid protected draft encoding"
    end

    def self.validate!(row)
      check_record(row)
      row
    end

    # Verify a full native stream. Draft JSON is parsed once complete; upload
    # bytes need only a digest unless a decoder requests them.
    class Verifier
      include ProtectedDraft

      def initialize(engine: nil, &on_complete)
        @engine, @on_complete = engine, on_complete
        @seen = Set.new
      end

      def accept(row)
        raise Invalid, "Invalid native history row" unless row.is_a?(Hash)
        unless KINDS.include?(row["kind"])
          raise Invalid, "Interrupted protected draft" if @head
          return
        end
        raise Invalid, "Wrong protected draft source" if @engine && row["engine"] != @engine
        chunk = check_record(row)
        data = row.fetch("data")
        if HEADS.include?(row["kind"])
          if @head || !@seen.add?(row.values_at("origin", "kind", "id"))
            raise Invalid, "Repeated or interrupted protected draft"
          end
          @head, @identity = row, header_digest(row)
          @digest, @index = Digest::SHA256.new, 0
          if row["table"] != TABLES.fetch("draft_file") || @on_complete
            @bytes = String.new(capacity: data.fetch("size"), encoding: Encoding::BINARY)
          end
          return
        end
        unless @head && row.values_at(*SUBJECT) == @head.values_at(*SUBJECT) &&
            row["kind"] == "#{@head.fetch('table')}_part" && data["head"] == @identity && data["index"] == @index
          raise Invalid, "Misplaced protected draft part"
        end
        meta = @head.fetch("data")
        unless chunk.bytesize == [PART_BYTES, meta["size"] - @index * PART_BYTES].min
          raise Invalid, "Wrong protected draft part size"
        end
        @digest.update(chunk)
        @bytes << chunk if @bytes
        @index += 1
        return unless @index == meta["parts"]
        raise Invalid, "Protected draft checksum mismatch" unless @digest.hexdigest == meta["sha256"]

        head, payload = @head, @bytes
        @head = @bytes = @identity = @digest = @index = nil
        if head["table"] == TABLES.fetch("draft_file")
          original = upload_row(head)
          @on_complete&.call(head, original, payload)
        else
          original = decode_draft(head, payload)
          @on_complete&.call(head, original, nil)
        end
        nil
      end

      def finish!
        raise Invalid, "Incomplete protected draft" if @head
        true
      end
    end

    class Decoder < Verifier
      def initialize(engine: nil, &block)
        raise ArgumentError, "A protected draft consumer is required" unless block
        super(engine: engine, &block)
      end
    end

    module_function

    def check_record(row)
      unless row.is_a?(Hash) && fields?(row, ROW_FIELDS + (row.key?("expires") ? ["expires"] : [])) &&
          ENGINES.include?(row["engine"]) && hex?(row["origin"], 32) &&
          id?(row["id"]) && id?(row["member"]) && row["original"].eql?({ "member" => row["member"] }) &&
          timestamp?(row["time"])
        raise Invalid, "Invalid protected draft reference"
      end
      type = TABLES.key(row["table"])
      data = row["data"]
      unless type && expiry?(type, row["time"], row["expires"]) && (!row.key?("expires") || row["expires"])
        raise Invalid, "Invalid protected draft expiry"
      end
      case row["kind"]
      when "#{row['table']}_head"
        upload = type == "draft_file"
        fields = upload ? FileDownloads.header_fields(data, HEAD_FIELDS + UPLOAD_FIELDS) : HEAD_FIELDS
        if type == "mail_draft" && data.is_a?(Hash) && data.key?("reply_signature")
          fields += ["reply_signature"]
        end
        unless fields?(data, fields) && hex?(data["signature"], 64) && hex?(data["sha256"], 64) &&
            (!data.key?("reply_signature") || hex?(data["reply_signature"], 64)) &&
            data["size"].is_a?(Integer) && data["size"].between?(1, upload ? MAX_BYTES : MAX_JSON_BYTES) &&
            data["parts"].eql?(data["size"].ceildiv(PART_BYTES))
          raise Invalid, "Invalid protected draft header"
        end
        if upload
          raise Invalid, "Invalid protected draft upload name" unless utf8?(data["name"])
          PostDraft.validate_file!(upload_row(row))
        end
        nil
      when "#{row['table']}_part"
        unless fields?(data, PART_FIELDS) && hex?(data["head"], 64) && data["index"].is_a?(Integer) &&
            data["index"].between?(0, MAX_PARTS - 1) && data["payload"].is_a?(String) &&
            data["payload"].bytesize.between?(4, PART_BYTES / 3 * 4) && data["payload"].ascii_only?
          raise Invalid, "Invalid protected draft part"
        end
        Base64.strict_decode64(data["payload"])
      else
        raise Invalid, "Invalid protected draft kind"
      end
    rescue ArgumentError, EncodingError
      raise Invalid, "Invalid protected draft encoding"
    end

    def validate_draft!(row, reference, reply_signature: nil)
      unless row.is_a?(Hash) && row.values_at("id", "member", "time").eql?(reference.values_at("id", "member", "time")) &&
          ["draft", "mail_draft"].include?(row["type"]) && TABLES[row["type"]] == reference["table"] &&
          row.values.all? { |value| !value.is_a?(String) || utf8?(value) }
        raise Invalid, "Mismatched protected draft identity"
      end
      if row["type"] == "draft"
        fields = %w[native_draft_id native_draft_digest]
        if fields.any? { |key| row.key?(key) }
          unless reference["engine"] != "smf20" && id?(row["native_draft_id"]) && hex?(row["native_draft_digest"], 64)
            raise Invalid, "Invalid protected forum draft binding"
          end
        end
        PostDraft.validate!(row.except(*fields))
        deadline = row["expires_at"]
      else
        if row.key?("native_draft_digest")
          unless reference.fetch("engine").start_with?("phpbb") && hex?(row["native_draft_digest"], 64) &&
              row.key?("imported_until") && row.key?("reply") == !reply_signature.nil?
            raise Invalid, "Invalid protected draft metadata"
          end
          MailDraft.validate_envelope!(row, ADDRESS_FIELDS)
        else
          MailDraft.validate!(row)
        end
        deadline = row["imported_until"]
        raise Invalid, "Mismatched protected draft reply" if reply_signature && !row.key?("reply")
      end
      raise Invalid, "Mismatched protected draft expiry" if deadline && deadline != reference["expires"]
      row
    end

    def decode_draft(head, payload)
      text = payload.force_encoding(Encoding::UTF_8)
      raise Invalid, "Invalid protected draft encoding" unless text.valid_encoding?
      row = JSON.parse(text, max_nesting: 5, allow_duplicate_key: false)
      validate_draft!(row, head, reply_signature: head.dig("data", "reply_signature"))
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected draft"
    end

    def upload_row(head)
      head.slice("id", "time").merge(head.fetch("data").slice(*UPLOAD_FIELDS, "downloads"), "type" => "draft_file")
    end

    def header_digest(row)
      Digest::SHA256.hexdigest(JSON.generate([row.values_at(*SUBJECT), row.fetch("data").sort]))
    end

    def fields?(hash, keys)
      hash.is_a?(Hash) && hash.size == keys.size && (hash.keys - keys).empty?
    end

    def id?(value) = PostDraft.positive?(value)
    def timestamp?(value) = PostDraft.timestamp?(value)
    def expiry?(type, time, expires)
      expires.nil? ? type != "mail_draft" : timestamp?(expires) && expires > time
    end

    def utf8?(value)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) && !value.include?("\0")
    end

    def hex?(value, length)
      value.is_a?(String) && value.bytesize == length && value.ascii_only? && /\A[0-9a-f]+\z/.match?(value)
    end

    private_class_method :check_record, :validate_draft!, :decode_draft, :upload_row, :header_digest, :fields?, :id?,
      :timestamp?, :expiry?, :utf8?, :hex?
  end
end
