module BoardMove
  # Private interchange carries edit metadata only. Previous body snapshots
  # and internal moderation logs have no place in this record.
  class EditRecord
    TIME_MAX = 4_294_967_295
    COUNT_MAX = 4_294_967_295
    FIELDS = %w[type post time count editor reason].freeze

    def self.valid_reason?(value)
      value.is_a?(String) && value.valid_encoding? && value.length <= 1_000 &&
        !value.match?(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/)
    end

    def self.validate!(row)
      raise Invalid, "Unexpected edit metadata fields" unless (row.keys - FIELDS).empty?
      positive_integer!(row["post"], 2**63 - 1, "post")
      positive_integer!(row["time"], TIME_MAX, "time")
      positive_integer!(row["count"], COUNT_MAX, "count")
      positive_integer!(row["editor"], 2**63 - 1, "editor") if row.key?("editor")
      raise Invalid, "Invalid edit reason" if row.key?("reason") && !valid_reason?(row["reason"])
      row
    end

    def self.positive_integer!(value, limit, field)
      raise Invalid, "Invalid edit #{field}" unless value.is_a?(Integer) && value.between?(1, limit)
    end
    private_class_method :positive_integer!
  end
end
