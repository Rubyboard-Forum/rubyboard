require "test_helper"
require "board_move/access_import"
require "board_move/access_export"

class ImportedAccessTest < ActiveSupport::TestCase
  setup do
    @forum = Category.create!(name: "Imported").forums.create!(name: "Held discussion", access_mode: "staff")
    @owner = create_member(name: "Owner", role: "owner")
    @existing = Group.create!(name: "Imported 1: Officers")
    @forum.forum_grants.create!(group: @existing, audience: "group", can_view: true, can_read: true)
    @author = archived_member("FormerOfficer", 10)
    @banned = archived_member("BannedMember", 11)
    @forum_banned = archived_member("ForumBanned", 12)
    @importer = BoardMove::AccessImport.new("source")
  end

  test "a repeated move keeps one label and never adopts an existing group with the same name" do
    names = [@existing.name, "Imported 7: Film Club", "Imported <Board>"]
    names.each_with_index do |name, i|
      @importer.add("type" => "access_group", "table" => "groups", "id" => 40 + i, "name" => name, "data" => {})
    end
    @importer.add("type" => "access_member", "table" => "memberships", "member" => 10, "group" => 40, "active" => true, "data" => {})
    @importer.apply!(authors: { 10 => @author.id }, forums: {})
    groups = Group.where.not(id: @existing.id).order(:id)
    assert_equal ["Imported 1: Officers (2)", "Imported 7: Film Club", "Imported 42: Imported Board"], groups.pluck(:name)
    assert_equal [@author.id], groups.first.members.ids
    assert_empty @existing.members
    assert_empty groups.first.forum_grants
    assert_empty ForumAccess.new(@author).ids_for(:read)
  end

  test "fresh groups and memberships are preserved without granting any permissions or activating accounts" do
    stamp = Time.now.to_i - 60
    rows = [
      { "type" => "access_group", "table" => "groups", "id" => 1, "name" => "Officers", "data" => { "native_admin" => 1 } },
      { "type" => "access_member", "table" => "user_group", "member" => 10, "group" => 1, "active" => true, "data" => { "leader" => 1, "user_pending" => 0 } },
      { "type" => "access_member", "table" => "user_group", "member" => 11, "group" => 1, "active" => false, "data" => {} },
      { "type" => "access_rule", "table" => "acl_groups", "forum" => 5, "group" => 1, "data" => { "auth_setting" => -1 } },
      { "type" => "access_ban", "table" => "banlist", "member" => 11, "starts" => stamp, "ends" => 0, "active" => true, "data" => { "reason" => "Existing ban" } },
      { "type" => "access_ban", "table" => "forum_bans", "forum" => 5, "member" => 12, "starts" => stamp, "ends" => 0, "active" => true, "data" => {} },
      { "type" => "access_ban", "table" => "banlist", "member" => 10, "starts" => stamp, "ends" => stamp + 1, "active" => true, "data" => {} }
    ]
    rows.each { |row| @importer.add(row) }
    assert_difference "Group.count", 1 do
      assert_no_difference %w[ForumGrant.count Sanction.count] do
        @importer.apply!(authors: { 10 => @author.id, 11 => @banned.id, 12 => @forum_banned.id }, forums: { 5 => @forum.id })
      end
    end
    reference = ImportReference.find_by!(source: "source", kind: "group", original_id: 1)
    group = Group.find(reference.local_id)
    assert_not_equal @existing, group
    assert_equal "Officers", reference.original_name
    assert_equal [@author.id], group.members.ids
    assert_empty group.forum_grants
    assert_empty @existing.members
    assert_equal "staff", @forum.reload.access_mode
    assert_empty ForumAccess.new(@author).ids_for(:read)
    assert_not @author.reload.login_allowed?
    assert @author.suspended?
    assert_equal "active", ArchiveIdentity.find_by!(member: @author).status
    assert_equal "restricted", ArchiveIdentity.find_by!(member: @banned).status
    assert_equal "restricted", ArchiveIdentity.find_by!(member: @forum_banned).status
    assert_equal rows.size, ImportedAccessRecord.where(source: "source").count
    rule = ImportedAccessRecord.where(kind: "access_rule").sole
    assert_equal @forum.id, rule.local_forum_id
    assert_equal(-1, rule.fields.fetch("data").fetch("auth_setting"))
    ban = ImportedAccessRecord.where(kind: "access_ban", local_member_id: @banned.id).sole
    assert_not_includes ban.payload_before_type_cast, "Existing ban"

    records = []
    package = Object.new
    package.define_singleton_method(:add) { |kind, **row| records << row.merge(type: kind) }
    BoardMove::AccessExport.new(package).write
    bans = records.select { |row| row[:type] == "access_ban" }
    assert_equal [@banned.id, @forum_banned.id].sort, bans.map { |row| row[:member] }.sort
    assert_equal @forum.id, bans.find { |row| row[:member] == @forum_banned.id }[:forum]
    assert_not bans.any? { |row| row[:member] == @author.id }
  end

  test "unknown or pending membership cannot create an accidental group assignment" do
    @importer.add({ "type" => "access_group", "table" => "groups", "id" => 2, "name" => "Guests", "data" => {} })
    @importer.add({ "type" => "access_member", "table" => "user_group", "member" => 99, "group" => 2, "active" => true, "data" => { "user_pending" => 0 } })
    @importer.add({ "type" => "access_member", "table" => "user_group", "member" => 10, "group" => 2, "active" => false, "data" => {} })
    assert_no_difference "Membership.count" do
      @importer.apply!(authors: { 10 => @author.id, 99 => @owner.id }, forums: {})
    end
    assert_equal 3, ImportedAccessRecord.where(source: "source").count
  end

  test "an active and pending pair stays unassigned in either order" do
    @importer.add({ "type" => "access_group", "table" => "groups", "id" => 2, "name" => "Review", "data" => {} })
    [[10, true], [11, false], [11, true], [10, false]].each do |id, active|
      @importer.add({ "type" => "access_member", "table" => "user_group", "member" => id, "group" => 2, "active" => active,
        "data" => { "user_id" => id, "group_id" => 2, "user_pending" => active ? 0 : 1 } })
    end
    assert_no_difference "Membership.count" do
      @importer.apply!(authors: { 10 => @author.id, 11 => @banned.id }, forums: {})
    end
    assert_equal 4, ImportedAccessRecord.where(source: "source", kind: "access_member").count
  end

  test "malformed pending state, contradictory IDs and implicit audiences cannot grant membership" do
    row = { "type" => "access_member", "table" => "user_group", "member" => 10, "group" => 2, "active" => true }
    [{}, { "user_pending" => nil }, { "user_pending" => "x" }, { "user_pending" => 1 },
      { "user_pending" => 0, "user_id" => 11 }, { "user_pending" => 0, "group_id" => 3 }].each do |invalid|
      assert_raises(BoardMove::Invalid) { @importer.add(row.merge("data" => invalid)) }
    end
    @importer.add(row.merge("table" => "members", "group" => 0, "data" => { "id_group" => 0 }))
    assert_no_difference "Membership.count" do
      @importer.apply!(authors: { 10 => @author.id }, forums: {})
    end
  end

  private

  def archived_member(name, source_id)
    member = Member.create!(name: name, suspended_at: Time.current)
    ImportReference.create!(source: "source", kind: "author", original_id: source_id, local_id: member.id)
    ArchiveIdentity.create!(member: member, status: "active")
    member
  end
end
