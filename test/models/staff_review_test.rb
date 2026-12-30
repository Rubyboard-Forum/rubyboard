require "test_helper"

class StaffReviewTest < ActiveSupport::TestCase
  def record(table, data, **fields)
    { "type" => "access_rule", "table" => table, "data" => data.stringify_keys }.merge(fields.stringify_keys)
  end

  def membership(member, group, table: "user_group", active: true)
    record(table, {}, type: "access_member", member: member, group: group, active: active)
  end

  def flagged(*records)
    BoardMove::StaffReview.new(records).member_ids.sort
  end

  test "phpBB uses explicit staff roles and positive admin permissions regardless of record order" do
    assert_equal [11, 12], flagged(
      membership(11, 7), membership(14, 7, active: false), membership(15, 8),
      record("acl_groups", { auth_role_id: 3 }, group: 7),
      record("acl_users", { auth_option_id: 4, auth_setting: 1 }, member: 12),
      record("acl_users", { auth_option_id: 4, auth_setting: -1 }, member: 13),
      record("acl_groups", { auth_role_id: 5 }, group: 8),
      record("acl_roles", { role_id: 3, role_type: "m_" }),
      record("acl_roles", { role_id: 5, role_type: "f_" }),
      record("acl_options", { auth_option_id: 4, auth_option: "a_board" }))
  end

  test "SMF checks extra groups, board assignments and positive permissions" do
    assert_equal [1, 2, 3, 4], flagged(
      membership(1, 1, table: "members"), membership(2, 8, table: "members"),
      membership(4, 4, table: "members"), membership(5, 5, table: "members"),
      record("moderator_groups", { id_group: 8 }),
      record("moderators", { id_member: 3 }),
      record("permissions", { id_group: 4, permission: "admin_forum", add_deny: 1 }),
      record("board_permissions", { id_group: 5, permission: "moderate_board", add_deny: 0 }))
  end

  test "SMF post-count staff permissions hold only the matching member and group" do
    assert_equal [10, 15], flagged(
      record("members", { id_member: 10, id_group: 0, id_post_group: 6 }, type: "access_member", member: 10, group: 6, active: false),
      record("members", { id_member: 11, id_group: 0, id_post_group: 7 }, type: "access_member", member: 11, group: 7, active: false),
      record("members", { id_member: 12, id_group: 0, id_post_group: 8 }, type: "access_member", member: 12, group: 6, active: false),
      record("members", { id_member: 99, id_group: 0, id_post_group: 6 }, type: "access_member", member: 13, group: 6, active: false),
      membership(14, 6, active: false),
      record("members", { id_member: 15, id_group: 0, id_post_group: 2 }, type: "access_member", member: 15, group: 2, active: false),
      record("board_permissions", { id_group: 6, permission: "moderate_board", add_deny: 1 }),
      record("board_permissions", { id_group: 7, permission: "moderate_board", add_deny: 0 }))
  end

  test "MyBB distinguishes a moderator user from a moderator group of the same number" do
    assert_equal [8, 10, 11], flagged(
      membership(10, 7, table: "users"), membership(11, 4, table: "users"), membership(12, 8, table: "users"),
      record("moderators", { id: 8, isgroup: 0 }), record("moderators", { id: 7, isgroup: 1 }),
      record("usergroups", { cancp: 1 }, type: "access_group", id: 4))
  end

  test "MyBB secondary ModCP group holds the identity but a display-only or inactive group does not" do
    assert_equal [10], flagged(
      membership(10, 2, table: "users"),
      membership(10, 8, table: "users"),
      membership(11, 8, table: "users", active: false),
      record("users", { uid: 12, usergroup: 2, additionalgroups: "", displaygroup: 8 }, type: "access_member", member: 12, group: 2, active: true),
      membership(13, 9, table: "users"),
      record("usergroups", { cancp: 0, issupermod: 0, canmodcp: 1 }, type: "access_group", id: 8),
      record("usergroups", { cancp: 0, issupermod: 0, canmodcp: 0 }, type: "access_group", id: 9))
  end

  test "SMF post-count moderation evidence holds the account without assigning a group or grant" do
    member = Member.create!(name: "PostCountModerator", suspended_at: Time.current)
    identity = ArchiveIdentity.create!(member: member, status: "active")
    access = BoardMove::AccessImport.new("smf-post-count-review")
    access.add(record("membergroups", { id_group: 6, min_posts: 50 }, type: "access_group", id: 6, name: "Post-count moderator"))
    access.add(record("members", { id_member: 10, id_group: 0, id_post_group: 6 }, type: "access_member", member: 10, group: 6, active: false))
    access.add(record("board_permissions", { id_group: 6, permission: "moderate_board", add_deny: 1 }))
    assert_no_difference %w[Membership.count ForumGrant.count] do
      access.apply!(authors: { 10 => member.id }, forums: {})
    end
    assert_equal "restricted", identity.reload.status
    assert_empty member.groups
    refute identity.eligible?
    refute member.reload.login_allowed?
  end

  test "MyBB ModCP evidence holds the account without restoring moderation rights" do
    member = Member.create!(name: "ImportedModCP", suspended_at: Time.current)
    identity = ArchiveIdentity.create!(member: member, status: "active")
    access = BoardMove::AccessImport.new("mybb-modcp-review")
    access.add(record("usergroups", { gid: 8, canmodcp: 1 }, type: "access_group", id: 8, name: "ModCP members"))
    access.add(record("users", { uid: 10, usergroup: 2, additionalgroups: "8" }, type: "access_member", member: 10, group: 8, active: true))
    assert_no_difference "ForumGrant.count" do
      access.apply!(authors: { 10 => member.id }, forums: {})
    end
    assert_equal "restricted", identity.reload.status
    assert_empty member.groups.flat_map(&:forum_grants)
    refute identity.eligible?
    refute member.reload.login_allowed?
  end

  test "an imported RubyBoard moderation group holds the identity without giving it any new rights" do
    member = Member.create!(name: "ArchiveMember", suspended_at: Time.current)
    identity = ArchiveIdentity.create!(member: member, status: "active")
    access = BoardMove::AccessImport.new("source")
    access.add(membership(4, 11, table: "memberships"))
    access.add(record("forum_grants", { can_moderate: true }, group: 11))
    access.apply!(authors: {4 => member.id}, forums: {})
    assert_equal "restricted", identity.reload.status
    assert_empty member.groups
    refute identity.eligible?
  end
end
