class Moderation::QueueForumFilter
  attr_reader :value

  def self.canonical(raw)
    return if raw.nil? || raw == ""
    if raw.is_a?(Integer) || (raw.is_a?(String) && raw.match?(/\A[1-9][0-9]{0,18}\z/))
      number = raw.to_i
      return number if number.between?(1, 2**63 - 1)
    end
    "unavailable"
  end

  def initialize(raw, forum_ids:)
    @value = self.class.canonical(raw)
    @forum_ids = forum_ids
  end

  def id
    value if value.is_a?(Integer)
  end

  def specified? = !value.nil?

  def invalid? = specified? && !@forum_ids.include?(id)

  def apply(scope)
    return scope.none if invalid?
    id ? scope.where(forum_id: id) : scope
  end

  def params
    specified? ? { forum_id: value } : {}
  end
end
