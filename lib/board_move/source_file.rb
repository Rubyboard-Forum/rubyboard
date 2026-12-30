module BoardMove
  # Private provenance only. Never use these fields for a path, public label,
  # alt text, publication timestamp or approval decision.
  module SourceFile
    TYPES = %w[image attachment].freeze

    def self.validate!(value)
      unless value.is_a?(Hash) && value.any? && value.all? { |key, field| valid_field?(key, field) }
        raise Invalid, "Invalid source file metadata"
      end
      value
    end

    def self.read(row)
      validate!(row["source_file"]) if row.key?("source_file")
    end

    def self.header_fields(data, keys)
      return keys unless data.is_a?(Hash) && read(data)
      keys + ["source_file"]
    end

    def self.valid_field?(key, field)
      case key
      when "uploaded"
        field.is_a?(Integer) && field.between?(0, 4_294_967_295)
      when "filename", "comment"
        limit = key == "filename" ? (1..8192) : (0..65_535)
        field.is_a?(String) && limit.cover?(field.bytesize) && field.valid_encoding? &&
          (field.encoding == Encoding::UTF_8 || field.ascii_only?) && !field.include?("\0")
      else
        false
      end
    end
    private_class_method :valid_field?
  end
end
