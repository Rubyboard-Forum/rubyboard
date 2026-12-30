require "cgi"
require "date"
require "digest"
require "json"

module BoardMove
  # Only global, explicitly selected holiday names and dates can leave the
  # calendar archive. Keep the native calendar disabled until its owner has
  # reviewed these rows in the native administration interface.
  class NativeHolidays
    TABLE = "calendar_holidays"
    ANNUAL = { "smf20" => "0004", "smf21" => "1004" }.freeze
    Candidate = Struct.new(:id, :date, :title, :stored, keyword_init: true) do
      def name = title&.unicode_normalize(:nfc)
      def folded = name&.downcase(:fold)
      def annual? = date.start_with?("annual-")
      def day = date[-5, 5]
    end
    private_constant :TABLE, :ANNUAL, :Candidate

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      raise Invalid, "Holiday restoration is unavailable for this native profile" unless ANNUAL.key?(engine)
    end

    def install(rows, catalog:)
      verify_schema!
      @db.require_transactional!([TABLE, "settings"])
      settings = locked_settings
      before = locked_holidays
      existing = Index.new
      before.each do |id, date, title|
        key = date_key(date, @engine)
        existing.add(Candidate.new(id: id, date: key, title: plain_title(title))) if key
      end
      rows = rows.sort_by { |row| row.fetch("id") }
      candidates = rows.map { |row| prepare(row) }
      incoming = Index.new
      candidates.compact.each { |candidate| incoming.add(candidate) }
      expected = before.dup
      counts = { catalog: catalog, inserted: 0, matched: 0, conflicts: 0, skipped: 0 }
      decisions = Digest::SHA256.new
      rows.zip(candidates).each do |row, candidate|
        state = if !candidate
          :skipped
        elsif existing.match?(candidate)
          :matched
        elsif incoming.ambiguous?(candidate) || existing.ambiguous?(candidate) || existing.unknown_overlap?(candidate)
          :conflicts
        else
          date = native_date(candidate.date)
          id = @db.insert(TABLE, event_date: date, title: candidate.stored)
          raise Invalid, "Invalid inserted native holiday identifier" unless id.is_a?(Integer) && id.between?(1, 65_535)
          expected << [id, date, candidate.stored]
          existing.add(candidate)
          :inserted
        end
        counts[state] += 1
        # New auto-increment IDs may differ after rollback. Bind the input,
        # exact stored fields, and decision instead of provisional IDs.
        decisions.update(JSON.generate([row.fetch("id"), state, candidate&.date, candidate&.stored]))
      end
      unless locked_holidays == expected.sort_by(&:first) && locked_settings == settings
        raise Invalid, "Native calendar changed during holiday restoration"
      end
      report(counts)
      binding = [settings, Digest::SHA256.hexdigest(JSON.generate(before)), decisions.hexdigest, counts]
      [counts.freeze, binding]
    end

    private

    # An annual occurrence can overlap a dated occurrence of the same name
    # on the same month/day. Disjoint dates and unrelated names can coexist.
    # Index exact keys and overlap groups to keep repeated dates linear.
    class Index
      def initialize
        @exact = Hash.new { |hash, key| hash[key] = Hash.new(0) }
        @annual = Hash.new(0)
        @fixed = Hash.new(0)
      end

      def add(row)
        @exact[[row.folded, row.date]][row.name] += 1
        groups(row)[[row.folded, row.day]] += 1
      end

      def ambiguous?(row)
        names = @exact[[row.folded, row.date]]
        (names.size > 1 || (!names.empty? && !names.key?(row.name))) || opposite(row)[[row.folded, row.day]].positive?
      end

      def match?(row) = @exact[[row.folded, row.date]][row.name].positive?

      def unknown_overlap?(row)
        @exact[[nil, row.date]].values.sum.positive? || opposite(row)[[nil, row.day]].positive?
      end

      private

      def groups(row) = row.annual? ? @annual : @fixed
      def opposite(row) = row.annual? ? @fixed : @annual
    end
    private_constant :Index

    def verify_schema!
      unless %w[calendar_holidays settings].all? { |table| @db.table_names.include?(table) }
        raise Invalid, "Native holiday restoration tables are absent"
      end
      columns = @db.query("SHOW FULL COLUMNS FROM {prefix}#{TABLE}").rows
      types = { "id_holiday" => /\Asmallint(?:\([0-9]+\))? unsigned\z/, "event_date" => /\Adate\z/, "title" => /\Avarchar\(255\)\z/ }
      unless columns.map(&:first).sort == types.keys.sort && columns.select { |column| column[4] == "PRI" }.map(&:first) == ["id_holiday"] &&
          columns.all? { |name, type, _, nullable, *| nullable == "NO" && types.fetch(name).match?(type.downcase) } &&
          columns.find { |column| column[0] == "id_holiday" }[6] == "auto_increment"
        raise Invalid, "Unexpected native holiday schema"
      end
      collation = columns.find { |column| column[0] == "title" }[2].to_s
      raise Invalid, "Unsupported native holiday title encoding" unless /\Autf8(?:mb[34])?_/.match?(collation)
      @unicode4 = collation.start_with?("utf8mb4_")
      settings = @db.query("SHOW COLUMNS FROM {prefix}settings").rows
      unless %w[variable value].all? { |name| settings.any? { |column| column[0] == name } }
        raise Invalid, "Unexpected native calendar settings schema"
      end
    end

    def locked_settings
      names = CalendarRecord::SMF_SETTINGS.map { |name| "'#{name}'" }.join(",")
      rows = @db.query("SELECT variable,value FROM {prefix}settings WHERE BINARY variable IN (#{names}) ORDER BY BINARY variable FOR UPDATE").rows
      unless rows.map(&:first).uniq.size == rows.size && rows.select { |name, _| name == "cal_enabled" } == [["cal_enabled", "0"]]
        raise Invalid, "Disable the native calendar explicitly before restoring holidays"
      end
      rows
    end

    def locked_holidays
      rows = @db.query("SELECT id_holiday,CAST(event_date AS CHAR),title FROM {prefix}#{TABLE} ORDER BY id_holiday FOR UPDATE").rows
      unless rows.all? { |id, _, _| id.is_a?(Integer) && id.between?(1, 65_535) }
        raise Invalid, "Unexpected native holiday identifier"
      end
      rows
    end

    def prepare(row)
      fields = row.fetch("fields")
      key = date_key(fields.fetch("event_date"), row.fetch("engine"))
      title = plain_title(fields.fetch("title"))
      return unless key && title && (key.start_with?("annual-") || !key.start_with?(ANNUAL.fetch(@engine) + "-"))
      # Both stock themes output stored holiday titles as HTML. Store only
      # escaped literal text and require exact fit in the native column.
      stored = CGI.escapeHTML(title)
      return unless stored.length <= 255 && (@unicode4 || !stored.match?(/[\u{10000}-\u{10ffff}]/u))
      Candidate.new(id: row.fetch("id"), date: key, title: title, stored: stored)
    end

    def date_key(value, engine)
      return unless value.is_a?(String) && /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.match?(value)
      year, month, day = value.split("-").map(&:to_i)
      return unless year.positive? && Date.valid_date?(year, month, day, Date::GREGORIAN)
      value.start_with?(ANNUAL.fetch(engine) + "-") ? "annual-#{value[-5, 5]}" : value
    end

    def native_date(value)
      value.start_with?("annual-") ? "#{ANNUAL.fetch(@engine)}-#{value[-5, 5]}" : value
    end

    def plain_title(value)
      return unless value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?)
      # Decode the native basic HTML escapes once. Decline unknown entities
      # rather than changing the displayed meaning of the source title.
      return if value.scan(/&(?:#[A-Za-z0-9]+|[A-Za-z][A-Za-z0-9]+);/).any? { |entity| CGI.unescapeHTML(entity) == entity }
      return if value.match?(/&#[^;\s]*(?:\s|\z)/)
      title = CGI.unescapeHTML(value)
      return if title.strip.empty? || title.match?(/[<>\[\][:cntrl:]\u2028\u2029]/)
      title
    end

    def report(counts)
      {
        matched: "matching native holiday definitions left unchanged",
        conflicts: "ambiguous or overlapping native holiday definitions retained privately",
        skipped: "invalid dates, unsupported encoding, or unsafe holiday names retained privately"
      }.each do |key, explanation|
        @issue.call(ProtectedCalendar.type, 0, "#{counts[key]} #{explanation}") if counts[key].positive?
      end
    end
  end
end
