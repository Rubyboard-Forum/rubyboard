require "test_helper"

class ImportAccessTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Angler")
    @club = Category.create!(name: "Club")
    @lake = @club.forums.create!(name: "Lake", access_mode: "public")
    @outside = @club.forums.create!(name: "Coast", access_mode: "staff")
    link(@lake, 71)
    link(@outside, 72, source: "sea")
    @path = admin_import_access_path("river")
  end

  test "only an owner may inspect members across imported forums" do
    get @path
    assert_redirected_to new_session_path
    sign_in @writer
    get @path
    assert_response :forbidden
    grant_moderation
    get @path, params: { member_name: @owner.name }
    assert_response :forbidden
    assert_not_includes response.body, "Original #71"
  end

  test "owner can compare six live rights by exact local name in just this import" do
    sign_in @owner
    get admin_import_audit_path("river")
    assert_select "a[href=?]", @path, text: "Compare guest and member access"
    ImportedAccessRecord.create!(source: "river", kind: "access_ban", position: 1, local_member_id: @writer.id,
      payload: { reason: "Secret historical reason" }.to_json)
    get @path
    assert_response :success
    assert_select "a[href=?]", admin_import_audit_path("river")
    assert_select "#original-forum-71 h2", "Original #71 · Lake"
    assert_select "a[href=?]", edit_admin_permission_path(@lake)
    assert_select "a[href=?]", edit_admin_permission_path(@outside), count: 0
    assert_rows 71, %w[Yes Yes No No No No]

    grant_moderation
    get @path, params: { member_name: "aNgLeR" }
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".acp-rights strong", "Member · Angler"
    assert_rows 71, %w[Yes Yes No No No No], %w[Yes Yes Yes Yes Yes Yes]
    assert_no_match(/Secret historical reason|Coast|Original #72|example\.test/, response.body)
    @lake.update!(access_mode: "staff")
    get @path, params: { member_name: @writer.name }
    assert_rows 71, %w[No No No No No No], %w[No No No No No No]
    get @path, params: { member_name: @owner.name }
    assert_match(/Host is a board owner/, response.body)
    assert_rows 71, %w[No No No No No No], %w[Yes Yes Yes Yes Yes Yes]
  end

  test "parent restrictions, inherited rules and active local bans follow the live policy" do
    @lake.forum_grants.create!(audience: "guests", can_view: true)
    @lake.forum_grants.create!(audience: "members", can_view: true, can_read: true, can_reply: true)
    child = @club.forums.create!(name: "Boats", parent: @lake, access_mode: "public")
    branch = @club.forums.create!(name: "Oars", parent: child, access_mode: "inherit")
    link(child, 88)
    link(branch, 89)
    first = child.start_topic(@writer, "Example", "Private post text").posts.first
    ForumBan.impose!(actor: @owner, post: first, revision: ForumBan.revision(first), duration: "60",
      confirm_name: "", reason: "Secret live reason")
    sign_in @owner
    get @path, params: { member_name: @writer.name }
    assert_response :success
    assert_rows 88, %w[Yes No No No No No], %w[Yes Yes No No No No]
    assert_select "#original-forum-88 .permission-why", /Guests · Parent Lake\s+blocks Read/
    assert_select "#original-forum-88 .permission-why", /Angler · Parent Lake\s+blocks New topic, Edit own/
    assert_select "#original-forum-88 .permission-why", /Active posting ban/
    assert_rows 89, %w[Yes No No No No No], %w[Yes Yes No Yes No No]
    assert_select "#original-forum-89 .permission-why", /Inherited from Boats/
    assert_no_match(/Secret live reason|Private post text/, response.body)
    ForumBan.find_by!(member: @writer, forum: child).update!(expires_at: Time.current)
    get @path, params: { member_name: @writer.name }
    assert_rows 88, %w[Yes No No No No No], %w[Yes Yes No Yes No No]
    assert_not_includes response.body, "Active posting ban"
  end

  test "unclaimed imports and suspended members never receive a simulated member row" do
    sign_in @owner
    dormant = Member.create!(name: "ArchiveAuthor", suspended_at: Time.current)
    ImportReference.create!(source: "river", kind: "author", original_id: 91, local_id: dormant.id)
    grant_moderation
    @writer.update!(suspended_at: Time.current)
    [@writer, dormant].each do |who|
      get @path, params: { member_name: who.name }
      assert_response :success
      assert_select "[role=status]", /#{who.name} cannot sign in/
      assert_rows 71, %w[Yes Yes No No No No]
    end
  end

  test "invalid source and forged selectors cannot broaden the preview" do
    sign_in @owner
    ImportReference.create!(source: "abandoned", kind: "forum", original_id: 94, local_id: 999_999)
    ImportReference.create!(source: "authors", kind: "author", original_id: 90, local_id: @writer.id)
    %w[missing abandoned authors].each do |source|
      get admin_import_access_path(source)
      assert_response :not_found
    end
    ["", " ", "Ang", "Angler%", @writer.email, "A" * 25, "<script>", ["Angler"], { name: "Angler" }].each do |name|
      get @path, params: { member_name: name }
      assert_response :unprocessable_content
      assert_select ".acp-rights", count: 0
      assert_select "input[name=member_name][value]", count: 0
    end
    [{ member_id: @owner.id }, { source: "sea" }, { forum_id: @outside.id }, { page: [1] }].each do |query|
      get @path, params: query
      assert_response :bad_request
    end
  end

  test "paging keeps the selected account and flags missing local destinations" do
    24.times { |i| link(@club.forums.create!(name: "Bay #{i}"), 100 + i) }
    ImportReference.create!(source: "river", kind: "forum", original_id: 900, local_id: 999_999)
    sign_in @owner
    get @path, params: { member_name: @writer.name }
    assert_select "section[id^=original-forum]", count: 25
    next_page = admin_import_access_path("river", member_name: @writer.name, page: 2)
    assert_select "a[rel=next][href=?]", next_page
    get next_page
    assert_select "#original-forum-900 h2", /Local forum unavailable/
    assert_select "#original-forum-900 a", count: 0
    assert_select "input[name=member_name][value=Angler]"
  end

  private

  def link(forum, id, source: "river")
    ImportReference.create!(source: source, kind: "forum", original_id: id, local_id: forum.id)
  end

  def grant_moderation
    team = Group.create!(name: "Review team")
    team.members << @writer
    @lake.forum_grants.create!(audience: "group", group: team, can_view: true, can_read: true, can_moderate: true)
  end

  def assert_rows(id, *expected)
    rows = css_select("#original-forum-#{id} .acp-rights")
    assert_equal expected, rows.map { |row| row.css("b").map(&:text) }
    rows.each { |row| assert_equal Admin::PermissionsController::RIGHTS.values, row.css("span").map(&:text) }
  end
end
