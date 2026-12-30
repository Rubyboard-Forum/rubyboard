require_relative "activity_record"
require_relative "protected_catalog"

module BoardMove
  ProtectedActivity = ProtectedCatalog.new("activity_record", "activity_catalog", "board activity", ActivityRecord,
    sequence: ActivityRecord::Sequence).freeze
end
