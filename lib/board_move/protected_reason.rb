require_relative "reason_record"
require_relative "protected_catalog"

module BoardMove
  ProtectedReason = ProtectedCatalog.new("reason_record", "reason_catalog", "reporting reasons", ReasonRecord,
    sequence: ReasonRecord::Sequence).freeze
end
