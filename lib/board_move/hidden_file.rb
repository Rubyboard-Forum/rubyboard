require "base64"
require "digest"
require "json"
require "set"
require_relative "protected_mail_file"
require_relative "source_file"
require_relative "file_downloads"

module BoardMove
  # Files belonging to pending or removed native posts are evidence only.
  # They never become a regular attachment or grant access to the parent.
  module HiddenFile
    HEAD = "hidden_file_head"
    PART = "hidden_file_part"
    MAX_BYTES = ProtectedMailFile::MAX_BYTES
    PART_BYTES = ProtectedMailFile::PART_BYTES
    MAX_PARTS = MAX_BYTES.ceildiv(PART_BYTES)
    MAX_SOURCE_FILE_JSON = (8192 + 65_535) * 6 + 256
    PARENT_KINDS = %w[pending removed].freeze
    PARENT_IDENTITY = {
      "rubyboard" => %w[topic_id member_id],
      "phpbb" => %w[post_id topic_id forum_id poster_id post_time],
      "mybb" => %w[pid tid fid uid dateline],
      "smf" => %w[id_msg id_topic id_board id_member poster_time]
    }.freeze
    ROW_FIELDS = %w[engine origin table kind id time original data].freeze
    OPTIONAL_FIELDS = %w[member expires].freeze
    HEAD_FIELDS = %w[parent_kind parent_id parent_table binding name size parts sha256].freeze
    LOCAL_FIELDS = %w[source_table source_id alt].freeze
    PART_FIELDS = %w[parent_kind head index payload].freeze
    IMMUTABLE_SUBJECT = %w[engine origin id time expires original].freeze
    SUBJECT = (IMMUTABLE_SUBJECT + ["member"]).freeze

    class ParentReference < Hash; end
    private_constant :ParentReference

    # The caller has accepted the historical row. Keep this predicate
    # independent of its text, which may be large.
    def self.parent?(row)
      return false unless row.is_a?(Hash)
      if row["engine"] == "rubyboard"
        return false unless row["kind"] == "removed" && row.dig("data", "removed_at").is_a?(String)
      end
      PARENT_KINDS.include?(row["kind"]) && parent_table?(row["engine"], row["table"]) &&
        id?(row["id"]) && row["original"].is_a?(Hash) &&
        (!row["original"].key?("post") || row["original"]["post"].eql?(row["id"]))
    end

    # A native file scan can keep these references without retaining the
    # original post body. The hash of the full accepted row binds later files.
    def self.parent_reference(row)
      require_relative "history_record" unless defined?(HistoryRecord)
      HistoryRecord.validate!(row)
      raise Invalid, "Invalid hidden file parent" unless parent?(row)

      fields = row.slice("engine", "origin", "kind", "table", "id", "time", "expires", *HistoryRecord::LINKS)
        .transform_values { |value| value.is_a?(String) ? value.dup.freeze : value }
      identity = PARENT_IDENTITY.fetch(row.fetch("engine").delete("0-9"))
      data = row.fetch("data").slice(*identity).select { |_, value| value.nil? || value.is_a?(Integer) }
      original = row.fetch("original").dup.freeze
      ParentReference.new.merge!(fields, "original" => original, "data" => data.freeze,
        "binding" => parent_binding(row).freeze).freeze
    end

    def self.each_record(parent:, id:, name:, bytes:, local: nil, downloads: 0, source_file: nil)
      unless block_given?
        return enum_for(__method__, parent: parent, id: id, name: name, bytes: bytes, local: local, downloads: downloads, source_file: source_file)
      end
      reference = parent.is_a?(ParentReference) ? parent : parent_reference(parent)
      unless id?(id) && name?(name) && bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_BYTES)
        raise Invalid, "Invalid hidden attachment or size"
      end

      base = reference.slice("engine", "origin", "time", "expires", "member").merge(
        "id" => id, "original" => reference.fetch("original").slice("member"))
      metadata = { "parent_kind" => reference.fetch("kind"), "parent_id" => reference.fetch("id"),
        "parent_table" => reference.fetch("table"), "binding" => reference.fetch("binding"), "name" => name,
        "size" => bytes.bytesize, "parts" => bytes.bytesize.ceildiv(PART_BYTES), "sha256" => Digest::SHA256.hexdigest(bytes) }
      metadata["downloads"] = downloads unless downloads.eql?(0)
      metadata.merge!(local.slice(*LOCAL_FIELDS)) if local
      metadata["source_file"] = JSON.generate(SourceFile.validate!(source_file).sort.to_h) unless source_file.nil?
      head = HistoryRecord.validate!(base.merge("table" => "hidden_files", "kind" => HEAD, "data" => metadata))
      identity = header_digest(head)
      yield head
      metadata.fetch("parts").times do |index|
        payload = Base64.strict_encode64(bytes.byteslice(index * PART_BYTES, PART_BYTES))
        part = { "parent_kind" => reference.fetch("kind"), "head" => identity, "index" => index, "payload" => payload }
        yield HistoryRecord.validate!(base.merge("table" => "hidden_part_#{index}", "kind" => PART, "data" => part))
      end
      nil
    end

    def self.source_file(data)
      return unless data.key?("source_file")
      encoded = data["source_file"]
      unless encoded.is_a?(String) && encoded.bytesize.between?(2, MAX_SOURCE_FILE_JSON) && encoded.valid_encoding? &&
          (encoded.encoding == Encoding::UTF_8 || encoded.ascii_only?)
        raise Invalid, "Invalid hidden attachment source metadata"
      end
      SourceFile.validate!(JSON.parse(encoded, max_nesting: 2, allow_duplicate_key: false))
    rescue JSON::ParserError
      raise Invalid, "Invalid hidden attachment source metadata"
    end

    def self.validate!(row)
      check_record(row)
      row
    end

    # Verify each file against a preceding native parent and a contiguous
    # sequence of bounded chunks. No full post text or file is accumulated.
    class Verifier
      include HiddenFile

      def initialize
        @parents = {}
        @seen = Set.new
      end

      def accept(row)
        raise Invalid, "Invalid native history row" unless row.is_a?(Hash)
        unless [HEAD, PART].include?(row["kind"])
          raise Invalid, "Interrupted hidden attachment" if @head
          if HiddenFile.parent?(row)
            reference = HiddenFile.parent_reference(row)
            key = reference.values_at("origin", "table", "id")
            raise Invalid, "Repeated hidden attachment parent" if @parents.key?(key)

            @parents[key] = reference
          end
          return
        end

        chunk = check_record(row)
        data = row.fetch("data")
        if row["kind"] == HEAD
          if @head || !@seen.add?(row.values_at("origin", "id"))
            raise Invalid, "Repeated or interrupted hidden attachment"
          end
          parent = @parents[[row["origin"], data["parent_table"], data["parent_id"]]]
          unless parent && parent.values_at("engine", "time", "expires", "member") == row.values_at("engine", "time", "expires", "member") &&
              parent.fetch("original").slice("member").eql?(row["original"]) &&
              parent.values_at("kind", "binding") == data.values_at("parent_kind", "binding")
            raise Invalid, "Hidden attachment parent or binding unavailable"
          end
          @head, @identity = row, header_digest(row)
          @index, @digest = 0, Digest::SHA256.new
          return
        end

        unless @head && row.values_at(*SUBJECT).eql?(@head.values_at(*SUBJECT)) &&
            data["parent_kind"] == @head.dig("data", "parent_kind") && data["head"] == @identity && data["index"] == @index
          raise Invalid, "Misplaced hidden attachment part"
        end
        metadata = @head.fetch("data")
        unless chunk.bytesize == [PART_BYTES, metadata["size"] - @index * PART_BYTES].min
          raise Invalid, "Wrong hidden attachment part size"
        end
        @digest.update(chunk)
        @index += 1
        if @index == metadata["parts"]
          raise Invalid, "Hidden attachment checksum mismatch" unless @digest.hexdigest == metadata["sha256"]

          @head = nil
        end
        nil
      end

      def finish!
        raise Invalid, "Incomplete hidden attachment" if @head
        true
      end
    end

    module_function

    def parent_binding(row)
      Digest::SHA256.hexdigest(JSON.generate([row.values_at("engine", "origin", "kind", "table", "id", "time", "expires"),
        row.fetch("original").sort_by(&:first), row.fetch("data").sort_by(&:first)]))
    end

    def header_digest(row)
      fields = row["engine"] == "rubyboard" ? HEAD_FIELDS + LOCAL_FIELDS : HEAD_FIELDS
      fields = header_fields(row.fetch("data"), fields)
      Digest::SHA256.hexdigest(JSON.generate([row.values_at(*IMMUTABLE_SUBJECT), row.fetch("data").values_at(*fields)]))
    end

    def check_record(row)
      unless row.is_a?(Hash) && (ROW_FIELDS - row.keys).empty? && (row.keys - ROW_FIELDS - OPTIONAL_FIELDS).empty? &&
          (row["engine"] == "rubyboard" || ENGINES.include?(row["engine"])) && hex?(row["origin"], 32) && id?(row["id"]) && timestamp?(row["time"]) &&
          (!row.key?("expires") || (timestamp?(row["expires"]) && row["expires"] > row["time"]))
        raise Invalid, "Invalid hidden attachment reference"
      end
      original = row["original"]
      unless original.is_a?(Hash) && (original.empty? || (original.keys == ["member"] && id?(original["member"]))) &&
          (!row.key?("member") || (original.key?("member") && id?(row["member"])))
        raise Invalid, "Invalid hidden attachment author reference"
      end
      data = row["data"]
      case row["kind"]
      when HEAD
        fields = HEAD_FIELDS
        if row["engine"] == "rubyboard"
          fields += LOCAL_FIELDS
          unless data.is_a?(Hash) && data["parent_kind"] == "removed" && id?(data["source_id"]) &&
              ((data["source_table"] == "post_attachments" && data["alt"].nil?) ||
              (%w[post_images imported_image_originals].include?(data["source_table"]) && name?(data["alt"])))
            raise Invalid, "Invalid removed RubyBoard file"
          end
        end
        unless row["table"] == "hidden_files" && fields?(data, header_fields(data, fields)) && PARENT_KINDS.include?(data["parent_kind"]) &&
            parent_table?(row["engine"], data["parent_table"]) && id?(data["parent_id"]) && hex?(data["binding"], 64) &&
            name?(data["name"]) && hex?(data["sha256"], 64) && data["size"].is_a?(Integer) &&
            data["size"].between?(1, MAX_BYTES) && data["parts"].eql?(data["size"].ceildiv(PART_BYTES))
          raise Invalid, "Invalid hidden attachment header"
        end
        nil
      when PART
        unless fields?(data, PART_FIELDS) && PARENT_KINDS.include?(data["parent_kind"]) && hex?(data["head"], 64) &&
            data["index"].is_a?(Integer) && data["index"].between?(0, MAX_PARTS - 1) &&
            row["table"] == "hidden_part_#{data['index']}" && data["payload"].is_a?(String) &&
            data["payload"].bytesize.between?(4, PART_BYTES / 3 * 4) && data["payload"].ascii_only?
          raise Invalid, "Invalid hidden attachment part"
        end
        Base64.strict_decode64(data["payload"])
      else
        raise Invalid, "Unexpected hidden attachment kind"
      end
    rescue ArgumentError
      raise Invalid, "Invalid hidden attachment encoding"
    end

    def header_fields(data, fields)
      fields = FileDownloads.header_fields(data, fields)
      return fields unless data.is_a?(Hash) && data.key?("source_file")
      HiddenFile.source_file(data)
      fields + ["source_file"]
    end

    def parent_table?(engine, table)
      return table == "posts" if engine == "rubyboard"
      ENGINES.include?(engine) && table == (engine.start_with?("smf") ? "messages" : "posts")
    end

    def fields?(hash, keys)
      hash.is_a?(Hash) && hash.size == keys.size && (hash.keys - keys).empty?
    end

    def id?(value)
      value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    end

    def timestamp?(value)
      value.is_a?(Integer) && value.between?(0, 2**32 - 1)
    end

    def name?(value)
      value.is_a?(String) && value.bytesize.between?(1, 1024) && value.valid_encoding? &&
        (value.encoding == Encoding::UTF_8 || value.ascii_only?) && !value.include?("\0")
    end

    def hex?(value, length)
      value.is_a?(String) && value.bytesize == length && value.ascii_only? && /\A[0-9a-f]+\z/.match?(value)
    end

    private_class_method :parent_binding, :header_digest, :check_record, :header_fields, :parent_table?, :fields?, :id?, :timestamp?, :name?, :hex?
  end
end
