require_relative "notice_record"
require_relative "protected_catalog"

module BoardMove
  ProtectedNotice = ProtectedCatalog.new("notice_record", "notice_catalog", "contact notice", NoticeRecord,
    sequence: NoticeRecord::Sequence).freeze
end
