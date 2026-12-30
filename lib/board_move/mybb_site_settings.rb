require_relative "site_settings_table"

module BoardMove
  class MybbSiteSettings < SiteSettingsTable
    NAMES = { "name" => "bbname", "topics_per_page" => "threadsperpage", "posts_per_page" => "postsperpage" }.freeze

    def initialize(db, engine)
      raise BoardTransfer::Invalid, "Unknown MyBB profile" unless engine == "mybb18"
      super(db, table: "settings", key: "name", value: "value", names: NAMES, clock: %w[timezoneoffset dstcorrection])
    end

    private

    def identity
      [columns.key?("sid") ? "sid" : "1", columns.key?("isdefault") ? "isdefault" : "1"].join(",")
    end

    def valid_row?(row) = row[1].is_a?(Integer) && row[1].positive? && row[2] == 1
    def hours = HOURS + ["8.5"]

    def decode(field, raw)
      # The stock posts-per-page editor accepts zero. showthread.php
      # and forumdisplay.php both fall back to twenty in this case.
      return 20 if field == "posts_per_page" && raw == "0"
      super
    end

    # bbname_orig appears in the archive without escaping. bbname is also
    # used in double-quoted attributes and in the mailer's From header.
    def decode_text(raw)
      super unless raw.include?("\\")
    end

    def encode_text(value)
      return if value.match?(/["\\]|&(?:[a-zA-Z0-9]+;|#)/)
      value
    end

    def encode_clock(fields)
      values = super
      values[0] = "+#{values.first}" if values && values.first.to_f.positive?
      values
    end
  end
end
