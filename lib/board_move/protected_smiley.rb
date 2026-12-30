require_relative "smiley_record"
require_relative "protected_catalog"

module BoardMove
  ProtectedSmiley = ProtectedCatalog.new("smiley_record", "smiley_catalog", "SMF smileys", SmileyRecord, sequence: SmileyRecord::Sequence).freeze
end
