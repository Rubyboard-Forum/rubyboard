require "minitest/autorun"
require_relative "../../../lib/board_move/smf_access_preview"

class SmfAccessPreviewTest < Minitest::Test
  ACTIONS = BoardMove::SmfAccessPreview::ACTIONS

  def setup
    @engine = "smf21"
    @rows = []
    @counts = BoardMove::SmfAccessPreview::TABLES.keys.to_h { |table| [table, 0] }
    [1, 2, 3, 4, 8, 9].each { |id| add("membergroups", id_group: id, group_name: "Group #{id}", min_posts: id == 4 ? 0 : -1) }
    add("permission_profiles", id_profile: 1, profile_name: "Default")
    add("permission_profiles", id_profile: 2, profile_name: "Read only")
    board(10, groups: "-1,0,4,8")
    board(20, groups: "0,4", profile: 2)
    board(30, groups: "8", parent: 20)
    member(11, primary: 0, post_group: 4)
    member(12, primary: 8, post_group: 4, additional: "9")
    member(13, primary: 1, post_group: 4)
    %w[post_new post_reply_any modify_own].each { |name| grant(0, name); grant(4, name) }
    grant(-1, "post_reply_any")
    %w[allow_guestAccess permission_enable_deny postmod_active warning_mute warning_moderate deny_boards_access].each do |name|
      setting(name, name == "allow_guestAccess" ? "1" : "0")
    end
    setting("board_manager_groups", "1")
  end

  def test_normal_members_and_guest_use_the_actual_profile_and_stored_post_group
    assert_rights [true, true, true, true, true], member: 11, forum: 10
    assert_rights [true, true, true, true, true], member: 12, forum: 10
    assert_rights [true, true, false, false, false], member: 11, forum: 20
    assert_rights [true, true, false, true, false], member: nil, forum: 10
    assert_rights [false, false, false, false, false], member: nil, forum: 20
    assert_rights [false, false, false, false, false], member: 11, forum: 30
    assert_rights [true, true, true, true, true], member: 12, forum: 30
    assert_includes rights(member: 12, forum: 30)[:notes], :independent_parent_acl
    board(40, groups: "9")
    board(41, groups: "8", parent: 40)
    member(14, primary: 8, post_group: 0)
    # SMF always includes stored post group 0, even for an explicit group.
    assert_rights [false, false, false, false, false], member: 14, forum: 40
    assert_rights [true, true, true, true, true], member: 14, forum: 41
  end

  def test_guest_global_setting_and_version_specific_board_denies
    change_setting("allow_guestAccess", "0")
    assert_rights [false, false, false, false, false], member: nil, forum: 10
    change_setting("allow_guestAccess", nil)
    assert_rights [false, false, false, false, false], member: nil, forum: 10
    change_setting("allow_guestAccess", "1")
    change_board(10, "deny_member_groups" => "9,-1")
    assert_rights [true, true, true, true, true], member: 12, forum: 10
    change_setting("deny_boards_access", "1")
    assert_rights [false, false, false, false, false], member: 12, forum: 10
    assert_rights [false, false, false, false, false], member: nil, forum: 10
    use_smf20
    assert_rights [true, true, true, true, true], member: 12, forum: 10
    assert_rights [true, true, false, true, false], member: nil, forum: 10
  end

  def test_enabled_deny_overrides_positive_global_and_profile_permissions
    grant(9, "post_new", allowed: 0)
    grant(9, "post_reply_any", allowed: 0, profile: nil)
    grant(9, "modify_own", allowed: 0)
    assert_rights [true, true, true, true, true], member: 12, forum: 10
    change_setting("permission_enable_deny", "1")
    assert_rights [true, true, false, false, false], member: 12, forum: 10
    assert_rights [true, true, true, true, true], member: 11, forum: 10
    remove_setting("permission_enable_deny")
    assert_rights [true, true, nil, nil, nil], member: 12, forum: 10
    assert_includes rights(member: 12, forum: 10)[:notes], :settings_unknown
  end

  def test_own_thread_only_and_review_held_submission_are_conditional
    grant(0, "post_reply_own", profile: 2)
    grant(0, "post_unapproved_topics", profile: 2)
    assert_rights [true, true, false, nil, false], member: 11, forum: 20
    assert_includes rights(member: 11, forum: 20)[:notes], :own_topics_only
    change_setting("postmod_active", "1")
    assert_rights [true, true, nil, nil, false], member: 11, forum: 20
    assert_includes rights(member: 11, forum: 20)[:notes], :approval_required
    grant(-1, "post_reply_own", profile: 2)
    change_board(20, "member_groups" => "-1,0,4")
    assert_rights [true, true, false, false, false], member: nil, forum: 20
  end

  def test_staff_is_explicitly_outside_the_ordinary_member_comparison
    assert_held :staff_scope, member: 13, forum: 10
    add("moderators", id_board: 20, id_member: 11)
    assert_held :staff_scope, member: 11, forum: 20
    assert_rights [true, true, true, true, true], member: 11, forum: 10
    add("moderator_groups", id_board: 10, id_group: 9)
    assert_held :staff_scope, member: 12, forum: 10
    change_setting("board_manager_groups", "1,4")
    assert_held :staff_scope, member: 11, forum: 10
    change_setting("board_manager_groups", nil)
    grant(4, "manage_boards", profile: nil)
    assert_held :staff_scope, member: 11, forum: 10
  end

  def test_direct_and_unresolved_bans_do_not_reveal_selectors
    ban(1, member: 12, post: 1)
    assert_rights [true, true, false, false, false], member: 12, forum: 10
    assert_includes rights(member: 12, forum: 10)[:notes], :direct_ban
    assert_rights [true, true, true, true, true], member: 11, forum: 10
    ban(2, member: 11, access: 1, active: false)
    assert_rights [true, true, true, true, true], member: 11, forum: 10
    ban(3, member: 0, access: 1, hostname: "synthetic.invalid")
    assert_rights [nil, nil, nil, nil, nil], member: 11, forum: 10
    assert_includes rights(member: 11, forum: 10)[:notes], :unresolved_ban
    assert_rights [nil, nil, false, false, false], member: 12, forum: 10
    assert_rights [nil, nil, false, nil, false], member: nil, forum: 10
    ban(4, member: 12, login: 1)
    assert_rights [false, false, false, false, false], member: 12, forum: 10
  end

  def test_warning_and_activation_limits
    member_data(11).each { |row| row["data"]["warning"] = 50 }
    change_setting("warning_mute", "40")
    assert_rights [true, true, false, false, false], member: 11, forum: 10
    change_setting("warning_mute", "60")
    change_setting("warning_moderate", "35")
    assert_rights [true, true, false, false, true], member: 11, forum: 10
    change_setting("postmod_active", "1")
    assert_rights [true, true, nil, nil, true], member: 11, forum: 10
    assert_includes rights(member: 11, forum: 10)[:notes], :warning_restriction
    member_data(11).each { |row| row["data"]["is_activated"] = 0 }
    assert_rights [false, false, false, false, false], member: 11, forum: 10
    assert_includes rights(member: 11, forum: 10)[:notes], :inactive_member
    member_data(11).each { |row| row["data"].delete("is_activated") }
    assert_held :activation_unknown, member: 11, forum: 10
  end

  def test_redirect_hierarchy_and_missing_evidence_are_conservative
    change_board(10, "redirect_required" => 1)
    assert_rights [true, false, false, false, false], member: 11, forum: 10
    assert_includes rights(member: 11, forum: 10)[:notes], :redirect_board
    change_board(10, "id_parent" => 90)
    assert_held :invalid_hierarchy, member: 11, forum: 10
    change_board(10, "id_parent" => 10)
    assert_held :invalid_hierarchy, member: 11, forum: 10
    change_board(10, "id_parent" => 0, "id_profile" => 90)
    assert_held :incomplete_evidence, member: 11, forum: 10
    assert_held :missing_forum, member: 11, forum: 999
    assert_held :missing_member, member: 999, forum: 20
    @counts["permissions"] += 1
    assert_held :incomplete_evidence, member: 11, forum: 20
  end

  def test_legacy_partial_archive_does_not_invent_redirects_or_unknown_guest_setting
    remove_setting("allow_guestAccess")
    @rows.find { |r| r["table"] == "boards" && r.dig("data", "id_board") == 10 }["data"].delete("redirect_required")
    assert_rights [true, nil, nil, nil, nil], member: 11, forum: 10
    assert_rights [nil, nil, false, nil, false], member: nil, forum: 10
    assert_includes rights(member: nil, forum: 10)[:notes], :settings_unknown
    assert_rights [false, false, false, false, false], member: nil, forum: 20
  end

  def test_malformed_membership_or_duplicate_permission_cannot_be_interpreted
    @rows.delete_if { |row| row["table"] == "members" && row["member"] == 12 && row["group"] == 9 }
    assert_held :invalid_evidence, member: 12, forum: 10
    grant(0, "post_new")
    assert_held :invalid_evidence, member: 11, forum: 10
  end

  private

  def rights(**args)
    BoardMove::SmfAccessPreview.new(engine: @engine, rows: @rows, tables: @counts).rights(**args)
  end

  def assert_rights(expected, **args) = assert_equal(expected, rights(**args).values_at(*ACTIONS))
  def assert_held(note, **args)
    result = rights(**args)
    assert_equal Array.new(5), result.values_at(*ACTIONS)
    assert_includes result[:notes], note
  end

  def add(table, **attributes)
    kind = BoardMove::SmfAccessPreview::TABLES.fetch(table, "access_rule")
    data = attributes.transform_keys(&:to_s)
    row = { "type" => kind, "table" => table, "data" => data }
    if kind == "access_ban"
      row["member"] = data.fetch("id_member", 0)
      row["active"] = false
    end
    @rows << row
    @counts[table] += 1 if @counts.key?(table)
    row
  end

  def board(id, groups:, parent: 0, profile: 1)
    add("boards", id_board: id, id_parent: parent, id_profile: profile, member_groups: groups,
      deny_member_groups: "", redirect_required: 0)
  end

  def change_board(id, attributes)
    @rows.find { |row| row["table"] == "boards" && row.dig("data", "id_board") == id }.fetch("data").merge!(attributes)
  end

  def member(id, primary:, post_group:, additional: "")
    data = { "id_member" => id, "id_group" => primary, "additional_groups" => additional, "id_post_group" => post_group,
      "is_activated" => 1, "warning" => 0 }
    memberships = [[primary, true]] + additional.split(",").map { |token| [token.to_i, true] }
    memberships << [post_group, false] if post_group.positive?
    memberships.each do |group, active|
      @rows << { "type" => "access_member", "table" => "members", "member" => id, "group" => group,
        "active" => active, "data" => data.dup }
    end
    @counts["members"] += 1
  end

  def member_data(id) = @rows.select { |row| row["table"] == "members" && row["member"] == id }

  def grant(group, permission, allowed: 1, profile: 1)
    table = profile ? "board_permissions" : "permissions"
    fields = { id_group: group, permission: permission, add_deny: allowed }
    fields[:id_profile] = profile if profile
    add(table, **fields)
  end

  def setting(name, value) = add("settings", variable: name, value: value)
  def change_setting(name, value)
    @rows.find { |r| r["table"] == "settings" && r.dig("data", "variable") == name }["data"]["value"] = value
  end
  def remove_setting(name) = @rows.delete_if { |r| r["table"] == "settings" && r.dig("data", "variable") == name }

  def use_smf20
    @engine = "smf20"
    @counts.delete("moderator_groups")
    remove_setting("board_manager_groups")
    remove_setting("deny_boards_access")
  end

  def ban(id, member:, access: 0, login: 0, post: 0, active: true, hostname: "")
    add("ban_groups", id_ban_group: id, cannot_access: access, cannot_login: login, cannot_post: post)
    row = add("ban_items", id_ban: id, id_ban_group: id, id_member: member, hostname: hostname, email_address: "", ip_low: nil, ip_high: nil)
    row["active"] = active
  end
end
