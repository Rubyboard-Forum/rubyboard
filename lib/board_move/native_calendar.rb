require_relative "native_catalog"
require_relative "protected_calendar"
require_relative "native_calendar_source"
require_relative "native_holidays"

module BoardMove
  class NativeCalendar < NativeCatalog
    attr_reader :restoration

    def initialize(db, engine, issue:)
      super(ProtectedCalendar, issue: issue)
      @db, @engine = db, engine
    end

    def apply(package, history:)
      @restoration = nil
      return super unless BoardMove.restore_holidays?
      catalog = BoardMove.holiday_catalog
      raise Invalid, "Choose HOLIDAY_CATALOG before restoring native holidays" unless catalog
      holidays = []
      engine = nil
      each_package_row(package) do |row|
        next unless row["catalog"] == catalog
        CalendarRecord.validate!(row)
        engine ||= row.fetch("engine")
        unless engine == row.fetch("engine") && %w[smf20 smf21].include?(engine)
          raise Invalid, "Selected holiday catalog belongs to another native profile"
        end
        holidays << row if row["kind"] == "holiday"
      end
      raise Invalid, "Selected calendar catalog has no holiday definitions" if holidays.empty?
      writer = NativeHolidays.new(@db, @engine, issue: @issue)
      super
      counts, binding = writer.install(holidays, catalog: catalog)
      @approval_input = [@approval_input, catalog, binding]
      @restoration = counts
    end

    private

    def capture?
      BoardMove.preserve_calendar? && %w[mybb18 smf20 smf21].include?(@engine)
    end

    def source_rows(recheck: false)
      # A second read verifies that rows stayed unchanged. Record each
      # review warning once, during the inventory pass.
      callback = recheck ? ->(*) {} : @issue
      NativeCalendarSource.new(@db, @engine, issue: callback).each
    end
  end
end
