require "base64"
require "digest"
require "json"
require "set"
require_relative "protected_mail_file"

module BoardMove
  # Native originals are never public downloads. The caller validates the
  # image and the installed rendition. HistoryCipher seals each bounded row.
  module ProtectedImage
    HEAD = "image_original_head"
    PART = "image_original_part"
    MAX_BYTES = 5 * 1024 * 1024
    PART_BYTES = ProtectedMailFile::PART_BYTES
    MAX_PARTS = MAX_BYTES.ceildiv(PART_BYTES)
    OWNER = { "image" => "post", "avatar" => "member" }.freeze
    ROW_FIELDS = %w[engine origin table kind id original time data].freeze
    HEAD_FIELDS = %w[kind id owner rendered binding size sha256 parts].freeze
    CAPTION_FIELDS = %w[caption rendered_caption].freeze
    PART_FIELDS = %w[head index payload].freeze
    SUBJECT = %w[engine origin id post member].freeze

    def self.each_record(kind:, id:, owner:, bytes:, rendered:, binding:, engine:, origin:, caption: nil, rendered_caption: nil)
      unless block_given?
        return enum_for(__method__, kind: kind, id: id, owner: owner, bytes: bytes, rendered: rendered,
          binding: binding, engine: engine, origin: origin, caption: caption, rendered_caption: rendered_caption)
      end
      require_relative "history_record" unless defined?(HistoryRecord)
      unless OWNER.key?(kind) && bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_BYTES) &&
          hex?(rendered, 64) && hex?(binding, 64) && hex?(origin, 32)
        raise Invalid, "Invalid original image or binding"
      end
      base = { "table" => "image_originals", "id" => id, OWNER.fetch(kind) => owner, "time" => 0 }
      parts = bytes.bytesize.ceildiv(PART_BYTES)
      data = { "kind" => kind, "id" => id, "owner" => owner, "rendered" => rendered, "binding" => binding,
        "size" => bytes.bytesize, "sha256" => Digest::SHA256.hexdigest(bytes), "parts" => parts }
      if caption != rendered_caption
        data.merge!("caption" => caption, "rendered_caption" => rendered_caption)
      end
      head = HistoryRecord.build(base.merge("kind" => HEAD, "data" => data), engine: engine, origin: origin)
      identity = header_digest(head)
      yield head
      parts.times do |index|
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

    def self.each_image(records)
      return enum_for(__method__, records) unless block_given?
      verifier = Verifier.new(collect: true)
      records.each do |row|
        image = verifier.accept(row)
        yield(*image) if image
      end
      verifier.finish!
    end

    # The store verifies interleaved history without accumulating image
    # bytes. Only recovery needs a buffer, and then only for one original.
    class Verifier
      include ProtectedImage

      def initialize(engine: nil, collect: false)
        @engine, @collect = engine, collect
        @seen = Set.new
      end

      def accept(row)
        raise Invalid, "Invalid native history row" unless row.is_a?(Hash)
        unless [HEAD, PART].include?(row["kind"])
          raise Invalid, "Interrupted original image" if @head || @collect
          return
        end
        raise Invalid, "Wrong original image source" if @engine && row["engine"] != @engine
        chunk = check_record(row)
        data = row.fetch("data")
        if row["kind"] == HEAD
          # Native avatar and attachment IDs have independent sequences.
          if @head || !@seen.add?([row["origin"], data["kind"], row["id"]])
            raise Invalid, "Repeated or interrupted original image"
          end
          @head, @identity = row, header_digest(row)
          @index, @digest = 0, Digest::SHA256.new
          @bytes = String.new(capacity: data["size"], encoding: Encoding::BINARY) if @collect
          return
        end
        unless @head && row.values_at(*SUBJECT) == @head.values_at(*SUBJECT) &&
            data["head"] == @identity && data["index"] == @index
          raise Invalid, "Misplaced original image part"
        end
        meta = @head.fetch("data")
        unless chunk.bytesize == [PART_BYTES, meta["size"] - @index * PART_BYTES].min
          raise Invalid, "Wrong original image part size"
        end
        @digest.update(chunk)
        @bytes << chunk if @collect
        @index += 1
        return unless @index == meta["parts"]
        raise Invalid, "Original image checksum mismatch" unless @digest.hexdigest == meta["sha256"]
        result = [@head, @bytes] if @collect
        @head = @bytes = nil
        result
      end

      def finish!
        raise Invalid, "Incomplete original image" if @head
        true
      end
    end

    module_function

    def header_digest(row)
      data = row.fetch("data")
      fields = data.key?("caption") ? HEAD_FIELDS + CAPTION_FIELDS : HEAD_FIELDS
      Digest::SHA256.hexdigest(JSON.generate([row.values_at(*SUBJECT), data.values_at(*fields)]))
    end

    def hex?(value, length)
      value.is_a?(String) && value.bytesize == length && value.ascii_only? && /\A[0-9a-f]+\z/.match?(value)
    end

    def check_record(row)
      raise Invalid, "Invalid original image record" unless row.is_a?(Hash)
      link = row.key?("post") ? "post" : "member"
      unless row.size == ROW_FIELDS.size + 1 && (row.keys - ROW_FIELDS) == [link] &&
          row["table"] == "image_originals" && row["time"].eql?(0) && ENGINES.include?(row["engine"]) &&
          hex?(row["origin"], 32) && [row["id"], row[link]].all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) } &&
          (link == "post" || row["id"] == row["member"]) && row["original"].eql?({ link => row[link] })
        raise Invalid, "Invalid original image reference"
      end
      data = row["data"]
      raise Invalid, "Invalid original image fields" unless data.is_a?(Hash) && data.keys.all?(String)
      case row["kind"]
      when HEAD
        fields = HEAD_FIELDS
        if data.key?("caption")
          fields += CAPTION_FIELDS
          valid = data.values_at(*CAPTION_FIELDS).all? do |label|
            label.is_a?(String) && label.valid_encoding? && label.length.between?(1, 250) &&
              !label.strip.empty? && !label.match?(/[[:cntrl:]\u2028\u2029]/)
          end
          raise Invalid, "Invalid original photo caption" unless valid && link == "post"
        end
        unless data.keys.sort == fields.sort && OWNER[data["kind"]] == link &&
            data["owner"].eql?(row[link]) && data["id"].eql?(row["id"]) &&
            %w[rendered binding sha256].all? { |key| hex?(data[key], 64) } &&
            data["size"].is_a?(Integer) && data["size"].between?(1, MAX_BYTES) &&
            data["parts"].eql?(data["size"].ceildiv(PART_BYTES))
          raise Invalid, "Invalid original image header"
        end
        nil
      when PART
        payload = data["payload"]
        unless data.keys.sort == PART_FIELDS && hex?(data["head"], 64) && data["index"].is_a?(Integer) &&
            data["index"].between?(0, MAX_PARTS - 1) && payload.is_a?(String) &&
            payload.bytesize.between?(4, PART_BYTES / 3 * 4) && payload.ascii_only?
          raise Invalid, "Invalid original image part"
        end
        Base64.strict_decode64(payload)
      else
        raise Invalid, "Unexpected original image record"
      end
    rescue ArgumentError
      raise Invalid, "Invalid original image encoding"
    end

    private_class_method :header_digest, :hex?, :check_record
  end
end
