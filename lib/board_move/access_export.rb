require_relative "access_record"

module BoardMove
  class AccessExport
    def initialize(package) = @package = package

    def write
      Group.find_each do |group|
        add("access_group", "groups", group.slice(:id, :name, :badge, :color), id: group.id, name: group.name)
      end
      Membership.find_each do |membership|
        add("access_member", "memberships", membership.slice(:member_id, :group_id),
          member: membership.member_id, group: membership.group_id, active: true)
      end
      Forum.find_each do |forum|
        add("access_rule", "forums", forum.slice(:access_mode, :parent_id), forum: forum.id)
      end
      ForumGrant.find_each do |grant|
        attributes = grant.slice(:audience, :can_view, :can_read, :can_create_topic, :can_reply, :can_edit, :can_moderate)
        add("access_rule", "forum_grants", attributes, forum: grant.forum_id, group: grant.group_id || 0)
      end
      Member.restricted.where.not(password_digest: [nil, ""]).find_each do |member|
        event = member.sanctions.order(id: :desc).first
        add("access_ban", "members", { "reason" => event&.reason, "kind" => event&.kind }, member: member.id,
          starts: member.suspended_at.to_i, ends: member.suspended_until&.to_i || 0, active: true)
      end
      ForumBan.find_each do |ban|
        add("access_ban", "forum_bans", { "reason" => ban.moderation_event.reason, "lifted_at" => ban.lifted_at&.to_i },
          member: ban.member_id, forum: ban.forum_id, starts: ban.created_at.to_i, ends: ban.expires_at&.to_i || 0,
          active: ban.lifted_at.nil? && (!ban.expires_at || ban.expires_at.future?))
      end
      # Preserve previous native rule evidence with its source and ID space,
      # without accidentally interpreting its historical subject as a local ID.
      ImportedAccessRecord.find_each do |record|
        historical = record.fields
        if record.local_member_id && AccessRecord.active_direct_ban?(historical) &&
            (historical["forum"].to_i.zero? || record.local_forum_id)
          add("access_ban", "previous_import", { "source" => record.source, "record_json" => record.payload },
            member: record.local_member_id, forum: record.local_forum_id || 0,
            starts: historical.fetch("starts", 0), ends: historical.fetch("ends", 0), active: true)
        else
          add("access_rule", "previous_import", { "source" => record.source, "record_json" => record.payload })
        end
      end
    end

    private

    def add(kind, table, data, **fields)
      @package.add(kind, table: table, data: data, **fields)
    end
  end
end
