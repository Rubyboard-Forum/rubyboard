require "base64"
require_relative "utf8_mediumtext"

module BoardMove
  # phpBB contact notices and parser metadata are evidence only. They are
  # neither a new contact address nor an instruction to enable outbound mail.
  module NoticeRecord
    ENGINES = %w[phpbb31 phpbb32 phpbb33].freeze
    KEYS = %w[catalog engine fields id kind type].freeze
    FIELDS = %w[text uid bitfield flags enabled].freeze
    PART_BYTES = Utf8Mediumtext::PART_BYTES
    MIN_FULL_PART = Utf8Mediumtext::MIN_FULL_PART
    MAX_BYTES = Utf8Mediumtext::MAX_BYTES
    MAX_PARTS = Utf8Mediumtext::MAX_PARTS

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.all?(String) && row.keys.sort == KEYS && row["type"] == "notice_record" &&
          ENGINES.include?(row["engine"]) && text?(row["catalog"], 32) && /\A[0-9a-f]{32}\z/.match?(row["catalog"]) &&
          row["id"].is_a?(Integer) && row["fields"].is_a?(Hash) && row["fields"].keys.all?(String)
        raise Invalid, "Invalid source contact notice"
      end
      fields = row["fields"]
      valid = case row["kind"]
      when "notice"
        row["id"] == 1 && valid_notice?(fields)
      when "part"
        row["id"].between?(1, MAX_PARTS) && fields.keys == ["text"] && text?(fields["text"], PART_BYTES) && !fields["text"].empty?
      else false
      end
      raise Invalid, "Invalid source contact notice text, parser metadata or part" unless valid
      row
    end

    def self.valid_notice?(fields)
      return false unless text?(fields["uid"], 8) && /\A[A-Za-z0-9]{0,8}\z/.match?(fields["uid"]) &&
        bitfield?(fields["bitfield"]) && text?(fields["flags"], 1) && /\A[0-7]\z/.match?(fields["flags"]) &&
        [0, 1, nil].include?(fields["enabled"]) && (fields["enabled"].nil? || fields["enabled"].is_a?(Integer))
      if fields.keys.sort == FIELDS.sort
        text?(fields["text"], PART_BYTES) && !fields["text"].empty?
      elsif fields.keys.sort == (FIELDS + %w[parts bytes]).sort && fields["text"] == ""
        count, bytes = fields.values_at("parts", "bytes")
        count.is_a?(Integer) && count.between?(2, MAX_PARTS) && bytes.is_a?(Integer) && bytes.between?(PART_BYTES + 1, MAX_BYTES) &&
          count.between?((bytes + PART_BYTES - 1) / PART_BYTES, (bytes + MIN_FULL_PART - 1) / MIN_FULL_PART)
      else
        false
      end
    end

    def self.bitfield?(value)
      text?(value, 252) && value.ascii_only? && Base64.strict_decode64(value).bytesize <= 189
    rescue ArgumentError
      false
    end

    # One notice per catalog, with independent part ordering. Keep only a
    # compact bitset and total length, never the raw notice body in the index.
    class Sequence
      def initialize
        @mask = @short = @bytes = 0
      end

      def accept(row)
        NoticeRecord.validate!(row)
        @engine ||= row.fetch("engine")
        @catalog ||= row.fetch("catalog")
        unless row["engine"] == @engine && row["catalog"] == @catalog
          raise Invalid, "Inconsistent native contact notice catalog"
        end
        fields = row.fetch("fields")
        if row["kind"] == "notice"
          raise Invalid, "Repeated native contact notice" unless @notice.nil?
          @notice = fields.key?("parts") ? fields.values_at("parts", "bytes") : false
        else
          bit = 1 << (row.fetch("id") - 1)
          raise Invalid, "Repeated native contact notice part" if (@mask & bit).positive?
          length = fields.fetch("text").bytesize
          @mask |= bit
          @short |= bit if length < MIN_FULL_PART
          @bytes += length
          raise Invalid, "Oversized native contact notice" if @bytes > MAX_BYTES
        end
      end

      def finish!
        valid = if @notice.is_a?(Array)
          count, size = @notice
          all = (1 << count) - 1
          final = 1 << (count - 1)
          @mask == all && @bytes == size && (@short & ~final).zero?
        else
          @notice == false && @mask.zero?
        end
        raise Invalid, "Incomplete native contact notice" unless valid
        true
      end
    end

    def self.text?(value, bytes)
      value.is_a?(String) && value.bytesize <= bytes && value.valid_encoding? &&
        (value.encoding == Encoding::UTF_8 || value.ascii_only?)
    end
    private_class_method :valid_notice?, :bitfield?, :text?
  end
end
