require "test_helper"

class ForumAccessTest < ActiveSupport::TestCase
  setup do
    @category = Category.create!(name: "Workshop")
    @reader = create_member
    @owner = create_member(name: "organiser", role: "owner")
    @team = Group.create!(name: "Builders")
    @root = forum("Projects")
  end

  test "root defaults preserve the guest and signed-in board" do
    assert_rights nil, @root, :view, :read
    assert_rights @reader, @root, :view, :read, :create_topic, :reply, :edit
    assert_rights @owner, @root, *ForumAccess::ACTIONS
    refute ForumAccess.new(@reader).allowed?(@root.id, :unknown)
    refute ForumAccess.new(@owner).allowed?(-1, :view)
  end

  test "audiences and groups without grants fail closed on private boards" do
    members = forum("Members", mode: "members")
    group = forum("Club", mode: "groups")
    staff = forum("Staff", mode: "staff")
    assert_equal [@root.id], Forum.visible_to(nil).pluck(:id)
    assert_equal [@root.id, members.id].sort, Forum.visible_to(@reader).pluck(:id).sort
    assert_equal [@root.id, members.id, group.id, staff.id].sort, Forum.visible_to(@owner).pluck(:id).sort
    @team.members << @reader
    grant(staff, can_moderate: true)
    assert_rights @reader, staff
    assert_rights @reader, group
    guest_rule = members.forum_grants.create!(audience: "guests", can_view: true, can_read: true)
    assert_rights nil, members
    assert_nil guest_rule.group_id
  end

  test "list-only rows reveal no posts, including to a permitted child moderator" do
    @root.update!(access_mode: "public")
    @root.forum_grants.create!(audience: "guests", can_view: true)
    @root.forum_grants.create!(audience: "members", can_view: true)
    child = forum("Ideas", parent: @root, mode: "public")
    @team.members << @reader
    grant(child, can_moderate: true, can_reply: true)
    post = child.start_topic(@owner, "Private title", "Private note").posts.first
    [nil, @reader].each do |actor|
      assert_rights actor, child, :view
      assert_includes Forum.listed_for(actor), @root
      assert_empty Forum.visible_to(actor)
      assert_empty Post.visible_to(actor)
    end
    assert_includes Post.visible_to(@owner), post
  end

  test "a group can add actions without overwriting the baseline or another group" do
    @root.update!(access_mode: "members")
    @root.forum_grants.create!(audience: "members", can_view: true, can_read: true)
    writers = Group.create!(name: "Writers")
    grant(@root, can_edit: true)
    grant(@root, group: writers, can_reply: true)
    assert_rights @reader, @root, :view, :read

    @team.members << @reader
    writers.members << @reader
    assert_rights @reader, @root, :view, :read, :reply, :edit
    @team.destroy!
    assert_rights @reader, @root, :view, :read, :reply
    assert_empty Membership.where(group_id: @team.id)
    assert_empty ForumGrant.where(group_id: @team.id)
    assert @reader.reload.login_allowed?
  end

  test "nested moderation follows its assigned branch and respects ancestor limits" do
    @team.members << @reader
    branch = forum("Club", parent: @root, mode: "groups")
    grant(branch, can_moderate: true, can_reply: true)
    leaf = forum("Archive", parent: branch)
    restricted = forum("Old posts", parent: leaf, mode: "public")
    sibling = forum("Other", parent: @root)
    access = ForumAccess.new(@reader)
    assert_equal [branch.id, leaf.id].sort, access.ids_for(:moderate).sort
    assert access.moderator?(leaf.id)
    refute access.moderator?(sibling)
    assert_rights @reader, restricted, :view, :read, :reply

    @root.update!(access_mode: "staff")
    [branch, leaf, restricted, sibling].each do |child|
      assert_rights nil, child
      assert_rights @reader, child
    end
    assert_rights @owner, leaf, *ForumAccess::ACTIONS
  end

  test "moving under another parent re-evaluates the complete subtree" do
    child = forum("Build logs", parent: @root)
    leaf = forum("Replies", parent: child)
    destination = forum("Private", mode: "staff")
    ForumAccess.with_request_cache do
      assert_includes Forum.visible_to(@reader), leaf
      child.update!(parent: destination)
      refute_includes Forum.listed_for(@reader), leaf
      child.update!(parent: nil)
      assert_includes Forum.visible_to(@reader), leaf
    end
  end

  test "the per-request cache isolates readers and refreshes on permission and membership changes" do
    @root.update!(access_mode: "groups")
    rule = grant(@root, can_reply: true)
    refute_same ForumAccess.for(@reader), ForumAccess.for(@reader)
    cached = nil
    ForumAccess.with_request_cache do
      cached = ForumAccess.for(@reader)
      assert_same cached, ForumAccess.for(@reader)
      refute cached.allowed?(@root, :reply)
      membership = @team.memberships.create!(member: @reader)
      assert ForumAccess.for(@reader).allowed?(@root, :reply)
      refute ForumAccess.for(nil).allowed?(@root, :read)
      rule.update!(can_reply: false)
      refute ForumAccess.for(@reader).allowed?(@root, :reply)
      membership.destroy!
      refute ForumAccess.for(@reader).allowed?(@root, :read)
    end
    refute_same cached, ForumAccess.for(@reader)
  end

  test "rolled back membership never remains cached" do
    @root.update!(access_mode: "groups")
    grant(@root)
    ForumAccess.with_request_cache do
      Membership.transaction(requires_new: true) do
        @team.memberships.create!(member: @reader)
        assert ForumAccess.for(@reader).allowed?(@root, :read)
        raise ActiveRecord::Rollback
      end
      refute ForumAccess.for(@reader).allowed?(@root, :read)
    end
  end

  test "stale and suspended accounts cannot retain private access" do
    @root.update!(access_mode: "members")
    @team.members << @reader
    grant(@root, can_moderate: true)
    stale = Member.find(@reader.id)
    ForumAccess.with_request_cache do
      assert ForumAccess.for(stale).moderator?(@root)
      @reader.update!(suspended_at: Time.current)
      refute ForumAccess.for(stale).allowed?(@root, :view)
    end
    stale.role = "owner"
    assert_rights stale, @root
    @owner.update!(suspended_at: Time.current)
    assert_rights @owner, @root
    pending = Member.create!(name: "waiting", email_less_status: "pending", password: "example password")
    refute @team.memberships.build(member: pending).valid?
    assert_rights pending, @root
  end

  test "invalid grant combinations are rejected before reaching the database" do
    [
      { audience: "group", can_view: true },
      { audience: "guests", group: @team },
      { audience: "guests", can_read: true },
      { audience: "guests", can_view: true, can_read: true, can_reply: true },
      { audience: "members", can_edit: true },
      { audience: "members", can_view: true, can_read: true, can_moderate: true },
      { audience: "unknown" }
    ].each do |fields|
      refute @root.forum_grants.build(**fields).valid?
    end
    grant(@root)
    assert_raises(ActiveRecord::RecordInvalid) { grant(@root) }
    assert_raises(ActiveRecord::RecordInvalid) { @root.update!(access_mode: "unknown") }
  end

  test "group fields are short plain text and colors use six hex digits" do
    group = Group.create!(name: "  Chess ", color: "#A011FF", badge: " Club ")
    assert_equal ["Chess", "#a011ff", "Club"], [group.name, group.color, group.badge]
    refute Group.new(name: "chess").valid?
    refute Group.new(name: " ").valid?
    refute Group.new(name: "x" * 49).valid?
    refute Group.new(name: "Cards", badge: "x" * 25).valid?
    refute Group.new(name: "Cards", badge: "<b>Badge</b>").valid?
    refute Group.new(name: "Cards", color: "#000000;background:red").valid?
    assert_equal "", Group.new(name: "Cards", badge: nil).badge
  end

  private

  def forum(name, parent: nil, mode: "inherit")
    @category.forums.create!(name: name, parent: parent, access_mode: mode)
  end

  def grant(forum, group: @team, **rights)
    forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, **rights)
  end

  def assert_rights(actor, forum, *expected)
    access = ForumAccess.new(actor)
    assert_equal expected, ForumAccess::ACTIONS.select { |action| access.allowed?(forum, action) }
  end
end
