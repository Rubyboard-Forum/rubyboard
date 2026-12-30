require "digest"
require "json"

module BoardMove
  # Provenance of a reopened case stays stable even when local IDs change.
  module ReportReopening
    TOMBSTONE = "report_reopening".freeze
    KEYS = %w[reopened_from reopened_predecessor].freeze

    def self.key(origin, table, id)
      Digest::SHA256.hexdigest(JSON.generate([origin, table, id]))
    end

    def self.validate!(row)
      fields = row.fetch("data")
      tombstone = row["kind"] == TOMBSTONE
      return if !tombstone && (fields.keys & KEYS).empty?
      correct_kind = if tombstone
        row["table"] == "historical_report_reopenings" && row["original"] == {} && row.slice(*HistoryRecord::LINKS).empty? &&
          fields.keys.sort == KEYS.sort && !row.key?("expires")
      else
        row["kind"] == "report" && row["table"] == "reports"
      end
      unless row["engine"] == "rubyboard" && correct_kind &&
          fields.slice(*KEYS).keys.sort == KEYS.sort && KEYS.all? { |key| fields[key].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(fields[key]) }
        raise Invalid, "Invalid report reopening provenance"
      end
    end
  end
end
