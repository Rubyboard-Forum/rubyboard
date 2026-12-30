# The current member's own signed-in profile and download share this projection.
# Old contact permissions never become RubyBoard preferences.
class EarlierVisibility < Data.define(:id, :engine, :online, :email)
  def self.for_member(member)
    return unless member&.login_allowed?
    identity = ArchiveIdentity.find_by(member_id: member.id)
    return unless identity&.claimed_at? && identity.status != "guest"
    owners = ImportReference.where(kind: "claimed_author", local_id: member.id).limit(2).pluck(:source, :original_id)
    return unless owners.one?

    source, original_id = owners.first
    records = ImportedHistory.available.where(source: source, kind: BoardMove::MemberVisibility::KIND,
      member_id: member.id).limit(2).to_a
    return unless records.one?
    record = records.first
    row = JSON.parse(record.payload)
    return unless row["member"] == original_id && row["engine"] == record.engine
    fields = row.fetch("data")
    online, email = case record.engine
    when "mybb18" then [fields.fetch("invisible").zero?, fields.fetch("hideemail").zero?]
    when "smf20", "smf21" then [fields.fetch("show_online") == 1, nil]
    else [fields.fetch("user_allow_viewonline") == 1, fields.fetch("user_allow_viewemail") == 1]
    end
    new(record.id, record.engine, online, email)
  end

  def download = { "engine" => engine, "show_online" => online, "allow_email" => email }.compact

  def self.discard!(member, selection)
    current = for_member(member)
    return unless current && current.id.to_s == selection
    ImportedHistory.where(id: current.id, member_id: member.id, kind: BoardMove::MemberVisibility::KIND).delete_all
  end
end
