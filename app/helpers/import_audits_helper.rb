module ImportAuditsHelper
  IMPORT_TYPES = {
    "access_group" => "Groups", "access_member" => "Memberships",
    "access_rule" => "Access rules", "access_ban" => "Restrictions"
  }.freeze

  # Raw ACL rows can contain IP ranges, mail addresses, provider identifiers
  # and internal notes. Show only rule keys and their values in the browser.
  ACCESS_FIELDS = %w[
    audience access_mode can_view can_read can_create_topic can_reply can_edit can_moderate
    auth_option auth_option_id auth_setting auth_role_id role_name role_type
    forum_type forum_status permission add_deny id_profile member_groups deny_member_groups
    canview canviewthreads canpostthreads canpostreply caneditposts canonlyviewownthreads
    isgroup banned active open
  ].freeze

  def import_types = IMPORT_TYPES

  def imported_history_label(kind)
    kind == BoardMove::HiddenFile::HEAD ? "Archived file" : kind.humanize
  end

  def rule_description(payload)
    fields = payload.fetch("data").slice(*ACCESS_FIELDS)
    fields.map { |key, value| "#{key} = #{value.to_s.first(120)}" }.join(" · ")
  end
end
