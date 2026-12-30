require "minitest/autorun"
require_relative "../../../lib/board_move/phpbb_access_preview"
require_relative "../../../lib/board_move/access_record"

class PhpbbAccessPreviewTest < Minitest::Test
  ENGINES = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
  ALL = { view: true, read: true, create_topic: true, reply: true, edit: true, notes: [] }.freeze
  NONE = ALL.transform_values { false }.merge(notes: []).freeze
  UNKNOWN = ALL.transform_values { nil }.merge(notes: [:incomplete]).freeze
  OPTIONS = %w[f_list f_read f_post f_reply f_edit f_noapprove m_edit m_lock a_board].freeze

  def setup
    @rows = []
    @guest = rule("users", user_id: 1, user_type: 2)
    @user = rule("users", user_id: 9, user_type: 0)
    @parent = rule("forums", forum_id: 4, parent_id: 0, forum_status: 0, forum_type: 0, forum_password_required: 0)
    @target = rule("forums", forum_id: 5, parent_id: 4, forum_status: 0, forum_type: 1, forum_password_required: 0)
    OPTIONS.each do |name|
      rule("acl_options", auth_option_id: option(name), auth_option: name,
        is_global: name.start_with?("f_") ? 0 : 1, is_local: name.start_with?("a_") ? 0 : 1)
    end
    group(11, 1)
    group(12, 9)
    rule("acl_roles", role_id: 6, role_type: "f_")
    OPTIONS.grep(/^f_/).each { |name| role_option(6, name, 1) }
    grant(12, "f_list", forum: 4)
    grant(12, nil, role: 6)
    grant(11, "f_list", forum: 4)
    grant(11, "f_list")
    grant(11, "f_read")
  end

  def test_normal_member_guest_and_role_expansion_on_every_version
    ENGINES.each do |engine|
      assert_equal ALL, rights(engine: engine)
      assert_equal NONE.merge(view: true, read: true), rights(member: nil, engine: engine)
    end
    grant(11, "f_post")
    grant(11, "f_reply")
    grant(11, "f_edit")
    assert_equal ALL.merge(edit: false, notes: [:approval]), rights(member: nil)
    assert_equal rights(member: nil), rights(member: 1)
  end

  def test_personal_overrides_role_then_never_wins_across_groups_and_personal_grants
    rule("acl_roles", role_id: 7, role_type: "f_")
    role_option(7, "f_edit", 0)
    grant(9, nil, role: 7, personal: true)
    assert_equal ALL.merge(edit: false), rights
    grant(9, "f_edit", personal: true)
    assert_equal ALL, rights
    group(13, 9)
    grant(13, "f_edit", 0)
    grant(13, "f_reply", -1)
    grant(9, "f_post", 0, personal: true)
    assert_equal ALL.merge(create_topic: false, edit: false), rights
    @rows.reverse!
    assert_equal ALL.merge(create_topic: false, edit: false), rights
  end

  def test_pending_and_exempt_group_leaders_skip_denials_too
    group(14, 9, pending: 1)
    grant(14, "f_read", 0)
    leader = group(15, 9, skip: 1, leader: 1)
    grant(15, "f_reply", 0)
    assert_equal ALL, rights
    leader["group_skip_auth"] = 0
    assert_equal ALL.merge(reply: false), rights
  end

  def test_role_never_and_queue_flag_are_independent
    group(13, 9)
    rule("acl_roles", role_id: 8, role_type: "f_")
    role_option(8, "f_noapprove", 0)
    grant(13, nil, role: 8)
    assert_equal ALL.merge(notes: [:approval]), rights
    role_option(8, "f_read", 0)
    assert_equal NONE.merge(view: true), rights
  end

  def test_hidden_branch_does_not_prevent_direct_read_or_grant_local_permissions
    grant(9, "f_list", 0, forum: 4, personal: true)
    grant(9, "f_edit", 0, forum: 0, personal: true)
    assert_equal ALL.merge(view: false), rights
    assert_equal NONE.merge(view: true, notes: [:non_posting]), rights(member: nil, forum: 4)
    @target["forum_type"] = 2
    assert_equal NONE.merge(notes: [:non_posting]), rights
  end

  def test_lock_and_moderator_global_local_or
    @target["forum_status"] = 1
    assert_equal NONE.merge(view: true, read: true, notes: [:locked]), rights
    grant(9, "m_edit", forum: 0, personal: true)
    grant(9, "m_edit", 0, personal: true)
    ENGINES.each do |engine|
      assert_equal ALL.merge(reply: engine != "phpbb33", notes: [:staff, :locked]), rights(engine: engine)
    end
    grant(12, "m_lock")
    assert_equal ALL.merge(notes: [:staff, :locked]), rights
  end

  def test_staff_does_not_invent_forum_rights_and_founder_ignores_bans
    grant(9, "a_board", personal: true, forum: 0)
    grant(9, "f_read", 0, personal: true)
    assert_equal NONE.merge(view: true, notes: [:staff]), rights
    @user["user_type"] = 3
    ban(9)
    assert_equal NONE.merge(view: true, notes: [:staff]), rights
  end

  def test_password_does_not_hide_listing_and_denials_stay_denied
    @target["forum_password_required"] = "1"
    assert_equal UNKNOWN.merge(view: true, notes: [:password]), rights
    assert_equal NONE.merge(view: true, read: nil, notes: [:password]), rights(member: nil)
    grant(9, "f_read", 0, personal: true)
    assert_equal NONE.merge(view: true, notes: [:password]), rights
  end

  def test_capture_time_direct_ban_and_contextual_exceptions
    ban(9, active: false, ends: 100)
    assert_equal ALL, rights
    ban(9)
    assert_equal NONE.merge(notes: [:banned]), rights
    assert_equal NONE.merge(view: true, read: true), rights(member: nil)
    ban(0, exclude: true)
    assert_equal UNKNOWN.merge(notes: [:ban_context]), rights
    ban(9, exclude: true)
    assert_equal ALL, rights
  end

  def test_inactive_unknown_and_nonmember_bot
    @user["user_type"] = 1
    assert_equal NONE.merge(notes: [:inactive]), rights
    @user["user_type"] = 2
    assert_equal UNKNOWN, rights
    assert_equal UNKNOWN, rights(member: 100)
    assert_equal UNKNOWN, rights(forum: 777)
    assert_equal UNKNOWN, rights(member: 0)
    assert_equal UNKNOWN, rights(member: "")
  end

  def test_counts_are_checked_including_tables_without_assignments
    assert_equal UNKNOWN, rights(tables: counts.except("acl_users"))
    assert_equal UNKNOWN, rights(tables: counts.merge("banlist" => 1))
    assert_equal UNKNOWN, rights(tables: counts.merge("users" => 8))
    assert_equal UNKNOWN, rights(engine: "phpbb34")
    @parent["parent_id"] = 5
    assert_equal UNKNOWN, rights
  end

  def test_duplicate_evidence_and_dangling_role_references
    grant(9, "f_post", personal: true)
    grant(9, "f_post", 0, personal: true)
    assert_equal UNKNOWN, rights
    @rows.pop
    assert_equal ALL, rights
    grant(12, nil, role: 70)
    assert_equal UNKNOWN, rights
    @rows.pop
    @rows << @rows.first
    assert_equal UNKNOWN, rights
  end

  def test_prior_captures_allow_only_known_principals_with_explicit_caveats
    inventory = counts
    @rows.reject! { |r| r["table"] == "users" }
    assert_equal UNKNOWN, rights(tables: inventory)
    @target.delete("forum_password_required")
    @parent.delete("forum_password_required")
    assert_equal ALL.merge(notes: [:account_unknown, :password_unknown]), rights(tables: inventory)
    assert_equal UNKNOWN, rights(member: 555, tables: inventory)
  end

  def test_string_numbers_and_missing_fields_are_not_coerced_to_zero
    @rows.each { |r| r["data"].transform_values!(&:to_s) }
    assert_equal ALL, rights(member: "9", forum: "5")
    @target["forum_password_required"] = "maybe"
    assert_equal UNKNOWN, rights
    @target.delete("forum_password_required")
    @user.delete("user_type")
    assert_equal UNKNOWN, rights
  end

  def test_repeated_queries_are_independent_and_do_not_change_evidence
    ban(0)
    @rows.each { |r| r.fetch("data").freeze; r.freeze }
    preview = BoardMove::PhpbbAccessPreview.new(engine: "phpbb33", rows: @rows.freeze, tables: counts.freeze)
    assert_equal ALL.merge(notes: [:ban_context]), preview.rights(member: 9, forum: 5)
    assert_equal NONE.merge(view: true, read: true, notes: [:ban_context]), preview.rights(member: nil, forum: 5)
    assert_equal UNKNOWN, preview.rights(member: 19, forum: 5)
    assert_equal ALL.merge(notes: [:ban_context]), preview.rights(member: 9, forum: 5)
  end

  def test_malformed_records_are_never_reinterpreted_as_grants
    corrupt = [nil, {}, { "table" => "forums", "data" => nil }]
    corrupt.each do |row|
      bad = BoardMove::PhpbbAccessPreview.new(engine: "phpbb33", rows: @rows + [row], tables: counts)
      assert_equal UNKNOWN, bad.rights(member: 9, forum: 5)
    end
    @target["parent_id"] = 777
    assert_equal UNKNOWN, rights
    @target["parent_id"] = 4
    grant(12, "f_read", 7)
    assert_equal UNKNOWN, rights
  end

  private

  def counts
    BoardMove::PhpbbAccessPreview::TABLES.to_h { |name| [name, 0] }.merge(@rows.map { |r| r.fetch("table") }.tally)
  end

  def rights(member: 9, forum: 5, engine: "phpbb33", tables: counts)
    @rows.each { |row| BoardMove::AccessRecord.validate!(row) }
    BoardMove::PhpbbAccessPreview.new(engine: engine, rows: @rows, tables: tables).rights(member: member, forum: forum)
  end

  def add(type, table, data, **fields)
    data = data.transform_keys(&:to_s)
    @rows << fields.transform_keys(&:to_s).merge("type" => type, "table" => table, "data" => data)
    data
  end

  def rule(table, **data)
    add("access_rule", table, data, forum: data.fetch(:forum_id, 0), member: data.fetch(:user_id, 0), group: data.fetch(:group_id, 0))
  end

  def group(id, user, pending: 0, skip: 0, leader: 0)
    add("access_member", "user_group", { user_id: user, group_id: id, user_pending: pending, group_leader: leader },
      member: user, group: id, active: pending.zero?)
    add("access_group", "groups", { group_id: id, group_skip_auth: skip }, id: id, name: "Group")
  end

  def ban(member, active: true, exclude: false, ends: 0)
    add("access_ban", "banlist", { ban_userid: member, ban_exclude: exclude ? 1 : 0 },
      member: member, active: active && !exclude, starts: 10, ends: ends)
  end

  def option(name) = OPTIONS.index(name) + 1

  def role_option(role, name, value)
    rule("acl_roles_data", role_id: role, auth_option_id: option(name), auth_setting: value)
  end

  def grant(id, name, value = 1, forum: 5, personal: false, role: 0)
    who = personal ? { user_id: id } : { group_id: id }
    rule(personal ? "acl_users" : "acl_groups", **who, forum_id: forum, auth_option_id: name ? option(name) : 0,
      auth_role_id: role, auth_setting: role.zero? ? value : 0)
  end
end
