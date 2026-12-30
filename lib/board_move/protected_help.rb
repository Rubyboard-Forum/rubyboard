require_relative "help_record"
require_relative "protected_catalog"

module BoardMove
  ProtectedHelp = ProtectedCatalog.new("help_record", "help_catalog", "MyBB help", HelpRecord).freeze
end
