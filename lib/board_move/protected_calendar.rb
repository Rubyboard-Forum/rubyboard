require_relative "calendar_record"
require_relative "protected_catalog"

module BoardMove
  ProtectedCalendar = ProtectedCatalog.new("calendar_record", "calendar_catalog", "calendar", CalendarRecord).freeze
end
