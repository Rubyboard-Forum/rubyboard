require "date"

module BoardMove
  # Only the existing local search filters cross the private move. Forum
  # and verified author references are separate remappable numeric IDs.
  module SearchRecord
    REQUIRED = %w[filters forum member name type].freeze
    FILTER_LIMITS = { "q" => 100, "author" => 24, "from" => 10, "to" => 10, "view" => 6 }.freeze
    MAX_ID = 2**63 - 1
    NAME_LIMIT = 48

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.all?(String) &&
          (row.keys.sort == REQUIRED || row.keys.sort == (REQUIRED + ["author_id"]).sort) &&
          row["type"] == "saved_search" && identifier?(row["member"]) &&
          row["forum"].is_a?(Integer) && row["forum"].between?(0, MAX_ID) &&
          valid_text?(row["name"], NAME_LIMIT, one_line: true)
        raise Invalid, "Invalid saved search record"
      end
      filters = row["filters"]
      unless filters.is_a?(Hash) && (filters.keys - FILTER_LIMITS.keys).empty? &&
          (!filters.key?("view") || filters["view"] == "topics") &&
          (row["forum"].positive? || filters.except("view").any?) && filters.all? do |key, value|
            valid_text?(value, FILTER_LIMITS.fetch(key), one_line: key != "q")
          end
        raise Invalid, "Invalid saved search filters"
      end
      if row.key?("author_id") && (!filters.key?("author") || !identifier?(row["author_id"]))
        raise Invalid, "Invalid saved search author reference"
      end
      start_date, end_date = date(filters["from"]), date(filters["to"])
      if start_date && end_date && start_date > end_date
        raise Invalid, "Invalid saved search date range"
      end
      row
    end

    def self.identifier?(value) = value.is_a?(Integer) && value.between?(1, MAX_ID)

    def self.valid_text?(value, limit, one_line:)
      return false unless value.is_a?(String)
      text = value.dup.force_encoding(Encoding::UTF_8)
      return false unless text.valid_encoding? && text.length.between?(1, limit) && text.strip == text && text.match?(/[^[:space:]]/)
      controls = one_line ? /[[:cntrl:]\u2028\u2029]/ : /[[:cntrl:]&&[^\t\r\n]]/
      !text.match?(controls)
    end

    def self.date(value)
      return if value.nil?
      raise Invalid, "Invalid saved search date" unless /\A\d{4}-\d{2}-\d{2}\z/.match?(value)
      Date.iso8601(value)
    rescue Date::Error
      raise Invalid, "Invalid saved search date"
    end
  end
end
