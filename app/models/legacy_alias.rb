# Old addresses from an earlier move are distinct from the ID map used
# by the current import. They never influence record counts or ownership.
class LegacyAlias < ApplicationRecord
  def self.resolve!(source:, kind:, original_id:)
    key = { source: source, kind: kind, original_id: original_id }
    ImportReference.find_by(key) || find_by!(key)
  end
end
