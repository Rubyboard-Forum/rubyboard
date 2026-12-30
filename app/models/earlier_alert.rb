# The view gets only these four facts. Native display names, extra data,
# targets and source-provided translations are private migration evidence.
class EarlierAlert < Data.define(:category, :read, :occurred_at, :engine)
  PHPBB = {
    "notification.type.post" => :reply, "notification.type.quote" => :quote,
    "notification.type.bookmark" => :bookmark, "notification.type.topic" => :topic,
    "notification.type.forum" => :reply
  }.freeze
  SMF = {
    %w[msg quote] => :quote, %w[msg mention] => :mention, %w[msg like] => :like,
    %w[topic reply] => :reply, %w[board topic] => :topic
  }.freeze

  def self.for_member(member)
    return ImportedHistory.none unless member&.login_allowed?
    claimed = ArchiveIdentity.where(member_id: member.id).where.not(status: "guest").where.not(claimed_at: nil)
    sources = ImportReference.where(kind: "claimed_author", local_id: member.id).select(:source)
    ImportedHistory.available.where(kind: BoardMove::AlertHistory::KINDS,
      member_id: claimed.select(:member_id), source: sources)
  end

  def self.from(record)
    fields = record.fields
    if record.engine == "smf21"
      category = SMF.fetch(fields.values_at("content_type", "content_action"), :other)
      read = fields.fetch("is_read").positive?
    else
      category = PHPBB.fetch(fields["notification_type_name"], :other)
      read = fields.fetch("notification_read") == 1
    end
    new(category, read, record.occurred_at, BoardMove::Guide::PROFILES.fetch(record.engine))
  end
end
