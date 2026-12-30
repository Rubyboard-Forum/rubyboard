require "test_helper"

class AdminAccessTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "organiser", role: "owner")
    @member = create_member(name: "River")
    @group = Group.create!(name: "Night crew")
    @category = Category.create!(name: "Lounge")
    @forum = @category.forums.create!(name: "News")
  end

  test "only owners can inspect or change permission settings and memberships" do
    get admin_groups_path
    assert_redirected_to new_session_path
    @group.memberships.create!(member: @member)
    @forum.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true, can_moderate: true)
    sign_in(@member)
    [admin_groups_path, edit_admin_group_path(@group), admin_permissions_path,
      edit_admin_permission_path(@forum), admin_preview_path].each do |url|
      get url
      assert_response :forbidden
      assert_not_includes response.body, @group.name
    end
    post admin_groups_path, params: { group: { name: "Rejected" } }
    assert_response :forbidden
    patch admin_group_path(@group), params: { group: { name: "Rejected" } }
    assert_response :forbidden
    post admin_group_memberships_path(@group), params: { member_name: @owner.name }
    assert_response :forbidden
    delete admin_group_membership_path(@group, @group.memberships.sole)
    assert_response :forbidden
    delete admin_group_path(@group), params: { confirm_name: @group.name }
    assert_response :forbidden
    patch admin_permission_path(@forum), params: { access_mode: "staff" }
    assert_response :forbidden
    assert_equal "inherit", @forum.reload.access_mode
    assert_equal [@member], @group.reload.members.to_a
    assert_equal "Night crew", @group.name
  end

  test "owners configure a group and manage active members without changing their role" do
    sign_in(@owner)
    get administration_path
    assert_select ".acp-menu a[href=?]", admin_groups_path
    get admin_groups_path
    assert_response :success
    assert_select "input[name='group[color]'][type=color]"
    post admin_groups_path, params: { group: { name: "Staff picks", badge: "Picker", color: "#2399ee", member_ids: [@member.id] } }
    group = Group.find_by!(name: "Staff picks")
    assert_redirected_to edit_admin_group_path(group)
    assert_empty group.memberships
    follow_redirect!
    assert_select "input[name=member_name]"
    patch admin_group_path(group), params: { group: { name: "Night owls", color: "#223366", badge: "" } }
    assert_response :see_other
    assert_equal "Night owls", group.reload.name
    assert_equal "", group.badge
    patch admin_group_path(group), params: { group: { color: "red;display:none" } }
    assert_response :unprocessable_content
    assert_equal "#223366", group.reload.color
    post admin_group_memberships_path(group), params: { member_name: "RiVer", role: "owner" }
    assert_response :see_other
    assert_equal @member, group.memberships.sole.member
    assert_equal "member", @member.reload.role
    follow_redirect!
    assert_select "a[href=?]", admin_preview_path(member_name: @member.name)
    suspended = create_member(name: "sleeper", suspended_at: Time.current)
    assert_no_difference "Membership.count" do
      [@member.name, suspended.name, @owner.email].each do |name|
        post admin_group_memberships_path(group), params: { member_name: name }
        assert_response :see_other
        assert flash[:alert]
      end
    end
    membership = group.memberships.sole
    delete admin_group_membership_path(@group, membership)
    assert_response :not_found
    delete admin_group_membership_path(group, membership)
    assert_response :see_other
    assert_empty group.memberships.reload
  end

  test "deletion requires the exact group name and preserves members and forums" do
    sign_in(@owner)
    @group.memberships.create!(member: @member)
    @forum.update!(access_mode: "groups")
    @forum.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true)
    delete admin_group_path(@group), params: { confirm_name: "wrong" }
    assert_response :see_other
    assert_equal 1, @group.reload.memberships.count
    delete admin_group_path(@group), params: { confirm_name: @group.name }
    assert_redirected_to admin_groups_path
    refute Group.exists?(@group.id)
    assert_empty @member.reload.groups
    assert_empty @forum.reload.forum_grants
    refute ForumAccess.new(@member).allowed?(@forum, :view)
  end

  test "owner can create a restricted forum without a public interval" do
    sign_in(@owner)
    %w[members staff groups].each do |mode|
      post admin_forums_path(@category), params: { forum: { name: mode, access_mode: mode } }
      assert_response :see_other
      assert_not ForumAccess.new(nil).allowed?(@category.forums.find_by!(name: mode), :view)
    end
    assert_no_difference "Forum.count" do
      post admin_forums_path(@category), params: { forum: { name: "bad", access_mode: ["staff"] } }
      assert_response :unprocessable_content
    end
  end

  test "a group only forum is hidden from guests and correctly previewed for members" do
    sign_in(@owner)
    @group.memberships.create!(member: @member)
    child = @category.forums.create!(name: "Local", parent: @forum)
    get admin_permissions_path
    assert_response :success
    assert_select "a[href=?]", edit_admin_permission_path(child)
    fields = permission_fields("groups")
    fields[:rules]["group_#{@group.id}"].merge!("view"=>"1", "read"=>"1", "reply"=>"1", "moderate"=>"1")
    patch admin_permission_path(@forum), params: fields
    assert_response :see_other
    assert_equal "groups", @forum.reload.access_mode
    assert_equal @group, @forum.forum_grants.sole.group
    assert ForumAccess.new(@member).allowed?(child, :moderate)
    get admin_preview_path
    assert_response :success
    assert_select "#forum_#{@forum.id} .acp-no", count: 6
    get admin_preview_path(member_name: "river")
    assert_response :success
    [@forum, child].each do |forum|
      assert_select "#forum_#{forum.id} .acp-yes", count: 4
      assert_select "#forum_#{forum.id} .acp-no", count: 2
    end
    get admin_preview_path(member_name: "nobody")
    assert_response :unprocessable_content
    assert_select ".acp-rights", count: 0
    fields = permission_fields("inherit")
    patch admin_permission_path(@forum), params: fields
    confirm_public_access(fields)
    assert_response :see_other
    assert_empty @forum.forum_grants.reload
  end

  test "public guest and member overrides can be reset and invalid writes roll back the whole matrix" do
    sign_in(@owner)
    fields = permission_fields("public")
    fields[:rules]["guests"]["read"] = "0"
    fields[:rules]["members"]["create_topic"] = "0"
    fields[:rules]["members"]["reply"] = "0"
    patch admin_permission_path(@forum), params: fields
    assert_response :see_other
    assert ForumAccess.new(nil).allowed?(@forum, :view)
    refute ForumAccess.new(nil).allowed?(@forum, :read)
    assert ForumAccess.new(@member).allowed?(@forum, :read)
    refute ForumAccess.new(@member).allowed?(@forum, :reply)
    fields = permission_fields("members")
    fields[:rules]["group_#{@group.id}"]["moderate"] = "1"
    patch admin_permission_path(@forum), params: fields
    assert_response :unprocessable_content
    assert_equal "public", @forum.reload.access_mode
    assert_equal 2, @forum.forum_grants.size
    refute ForumAccess.new(nil).allowed?(@forum, :read)
    fields = permission_fields("inherit")
    patch admin_permission_path(@forum), params: fields
    confirm_public_access(fields)
    assert_response :see_other
    assert ForumAccess.new(nil).allowed?(@forum, :read)
    assert ForumAccess.new(@member).allowed?(@forum, :reply)
  end

  test "malformed matrices and stale revisions cannot replace existing rules" do
    sign_in(@owner)
    @forum.update!(access_mode: "members")
    @forum.forum_grants.create!(audience: "members", can_view: true)
    stale = permission_fields("staff")
    Group.create!(name: "More people")
    patch admin_permission_path(@forum), params: stale
    assert_response :conflict
    fields = permission_fields("public")
    fields[:rules]["guests"]["reply"] = "1"
    patch admin_permission_path(@forum), params: fields
    assert_response :unprocessable_content
    fields[:rules]["guests"].delete("reply")
    patch admin_permission_path(@forum), params: fields
    assert_response :unprocessable_content
    assert_equal "members", @forum.reload.access_mode
    assert_equal "members", @forum.forum_grants.sole.audience
    refute @forum.forum_grants.sole.can_read?
  end

  test "permission explanations identify matching group, rule source and the limiting parent" do
    @forum.update!(access_mode: "groups")
    @group.memberships.create!(member: @member)
    @forum.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true)
    inherited = @category.forums.create!(name: "Inherited workshop", parent: @forum)
    explicit = @category.forums.create!(name: "Explicit workshop", parent: inherited, access_mode: "public")
    sign_in(@owner)
    get admin_preview_path(member_name: @member.name)
    assert_response :success
    assert_select ".permission-why", /Group Night crew grants View, Read/
    assert_select ".permission-why", /Inherited from News/
    assert_select ".permission-why", /Parent restriction at Inherited workshop removes New topic, Reply, Edit own/
    assert_select "##{ActionView::RecordIdentifier.dom_id(explicit)} .acp-yes", count: 2
  end

  test "publicising a private forum requires a signed diff including newly exposed descendants" do
    @forum.update!(access_mode: "staff")
    child = @category.forums.create!(name: "Inherited", parent: @forum)
    @category.forums.create!(name: "Still private", parent: @forum, access_mode: "staff")
    sign_in(@owner)
    fields = permission_fields("public")
    patch admin_permission_path(@forum), params: fields
    assert_response :success
    assert_select "h1", "Review public access for News"
    assert_select ".access-diff", count: 2
    assert_select ".access-diff", /Inherited Before: Hidden After: View, Read/
    refute ForumAccess.new(nil).allowed?(child, :read)
    assert_equal "staff", @forum.reload.access_mode
    original_token = css_select("input[name=confirmation]").first["value"]

    added = @category.forums.create!(name: "New private subforum", parent: @forum)
    patch admin_permission_path(@forum), params: fields.merge(confirmation: original_token)
    assert_response :conflict
    assert_select ".access-diff", count: 3
    refute ForumAccess.new(nil).allowed?(added, :read)
    confirmation = css_select("input[name=confirmation]").first["value"]
    patch admin_permission_path(@forum), params: fields.merge(confirmation: confirmation)
    assert_response :see_other
    assert ForumAccess.new(nil).allowed?(child, :read)
    assert ForumAccess.new(nil).allowed?(added, :read)
    refute ForumAccess.new(nil).allowed?(@category.forums.find_by!(name: "Still private"), :read)
  end

  test "reparenting a private branch cannot expose inherited descendants without fresh confirmation" do
    @forum.update!(access_mode: "staff")
    branch = @category.forums.create!(name: "Private branch", parent: @forum)
    inherited = @category.forums.create!(name: "Inherited child", parent: branch)
    private_child = @category.forums.create!(name: "Restricted child", parent: branch, access_mode: "staff")
    public_parent = @category.forums.create!(name: "Public parent", access_mode: "public")
    sign_in(@owner)
    fields = { forum: { name: branch.name, description: branch.description, parent_id: public_parent.id } }
    patch forum_path(branch), params: fields
    assert_response :success
    assert_select ".access-diff", count: 2
    assert_equal @forum.id, branch.reload.parent_id
    refute ForumAccess.new(nil).allowed?(inherited, :read)
    old_token = css_select("input[name=confirmation]").first["value"]

    extra = @category.forums.create!(name: "Added child", parent: branch)
    patch forum_path(branch), params: fields.merge(confirmation: old_token)
    assert_response :conflict
    assert_select ".access-diff", count: 3
    refute ForumAccess.new(nil).allowed?(extra, :read)
    token = css_select("input[name=confirmation]").first["value"]
    patch forum_path(branch), params: fields.merge(confirmation: token)
    assert_redirected_to forum_path(branch)
    assert_equal public_parent.id, branch.reload.parent_id
    assert ForumAccess.new(nil).allowed?(inherited, :read)
    assert ForumAccess.new(nil).allowed?(extra, :read)
    refute ForumAccess.new(nil).allowed?(private_child, :read)
  end

  private

  def confirm_public_access(fields)
    assert_response :success
    token = css_select("input[name=confirmation]").first["value"]
    patch admin_permission_path(@forum), params: fields.merge(confirmation: token)
  end

  def permission_fields(mode)
    get edit_admin_permission_path(@forum)
    assert_response :success
    rules = {}
    css_select("input[name^='rules']").each do |input|
      next if input["type"] == "checkbox" && !input["checked"]
      key, right = input["name"].scan(/\[([^\]]+)\]/).flatten
      (rules[key] ||= {})[right] = input["value"]
    end
    { access_mode: mode, rules: rules, revision: css_select("input[name=revision]").first["value"] }
  end
end
