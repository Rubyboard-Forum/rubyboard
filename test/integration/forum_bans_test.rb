require "test_helper"

class ForumBansTest < ActionDispatch::IntegrationTest
  setup do
    @mod = create_member(name: "Maple")
    @writer = create_member(name: "Oak")
    @owner = create_member(name: "Cedar", role: "owner")
    @team = Group.create!(name: "Guides", color: "#216834")
    @team.memberships.create!(member: @mod)
    category = Category.create!(name: "Trees")
    @forum = category.forums.create!(name: "Trails", access_mode: "public")
    @other = category.forums.create!(name: "Books")
    @child = category.forums.create!(name: "Walks", parent: @forum)
    @grant = @forum.forum_grants.create!(group: @team, audience: "group", can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@writer, "Walk", "Take the path by the lake.")
    @entry = @topic.posts.first
  end

  test "tools are visible only with moderation rights and never act on GET" do
    get topic_path(@topic)
    assert_select ".post-tools", count: 0
    sign_in(@writer)
    get topic_path(@topic)
    assert_select ".post-tools", count: 0
    get new_post_forum_ban_path(@entry)
    assert_response :forbidden
    post post_forum_ban_path(@entry), params: payload
    assert_response :forbidden
    delete session_path
    sign_in(@mod)
    get topic_path(@topic)
    assert_select ".posthead .post-tools a[aria-label][title]", count: 5
    assert_select ".post-tool.lock[title=?][href=?]", "Lock author edits", edit_post_edit_lock_path(@entry)
    assert_select ".post-tool.warn[href=?]", new_post_warning_path(@entry)
    assert_select ".post-tool.edit[href=?]", edit_staff_post_path(@entry)
    assert_select ".post-tool.ban[href=?]", new_post_forum_ban_path(@entry)
    get new_post_forum_ban_path(@entry)
    assert_response :success
    assert_select "a[href=?]", admin_sanction_path(@writer), count: 0
    assert_equal 0, ForumBan.count
  end

  test "posting ban is local, reversible and leaves an encrypted log" do
    sign_in(@mod)
    data = payload
    assert_difference ["ForumBan.count", "ModerationEvent.count"] do
      post post_forum_ban_path(@entry), params: data
      assert_redirected_to post_path(@entry)
    end
    ban = ForumBan.sole
    assert_not_includes ban.moderation_event.reason_before_type_cast, data[:reason]
    assert_includes ban.moderation_event.reason, data[:reason]
    post post_forum_ban_path(@entry), params: data
    assert_response :conflict
    get topic_path(@topic)
    assert_select ".post-tool.ban[href=?]", edit_forum_ban_path(ban)
    get forum_bans_path
    assert_select "a[href=?]", edit_forum_ban_path(ban)
    access = ForumAccess.new(@writer)
    assert access.allowed?(@forum, :read)
    %i[reply edit create_topic].each do |action|
      assert_not access.allowed?(@forum, action)
      assert access.allowed?(@other, action)
      assert access.allowed?(@child, action)
    end
    assert @writer.reload.login_allowed?
    reader = open_session
    reader.sign_in(@writer)
    reader.get topic_path(@topic)
    reader.assert_select "#composer", count: 0
    reader.assert_select ".notice", /Posting is disabled for your account/
    assert_not_includes reader.response.body, data[:reason]
    reader.get forum_path(@forum)
    reader.assert_select ".notice", /Posting is disabled for your account/
    reader.post topic_posts_path(@topic), params: { submission_key: SecureRandom.uuid, body: "Blocked" }
    reader.assert_response :forbidden
    reader.get forum_bans_path
    reader.assert_response :forbidden
    reader.get edit_forum_ban_path(ban)
    reader.assert_response :not_found
    reader.patch forum_ban_path(ban), params: { reason: "No", revision: ban.moderation_event_id }
    reader.assert_response :not_found
    patch forum_ban_path(ban), params: { reason: "Changed", revision: "0" }
    assert_response :conflict
    patch forum_ban_path(ban), params: { reason: "All clear", revision: ban.moderation_event_id }
    assert_redirected_to forum_bans_path
    assert_empty ForumBan.active
    assert ForumAccess.new(@writer).allowed?(@forum, :reply)
    assert_equal 2, ModerationEvent.count
    post post_forum_ban_path(@entry), params: data
    assert_response :conflict
  end

  test "time limit automatically expires and the same record can then be renewed" do
    sign_in(@mod)
    post post_forum_ban_path(@entry), params: payload
    travel 16.minutes do
      assert_empty ForumBan.active
      assert ForumAccess.new(@writer).allowed?(@forum, :reply)
      post post_forum_ban_path(@entry), params: payload.merge(duration: "ban", confirm_name: "Oak")
      assert_response :see_other
      assert_nil ForumBan.active.sole.expires_at
    end
  end

  test "owner has an additional board-wide option and bans require confirmation" do
    sign_in(@owner)
    get new_post_forum_ban_path(@entry)
    assert_select "a[href=?]", admin_sanction_path(@writer)
    [ { duration: "ban" }, { duration: "ban", confirm_name: "oak" }, { duration: "0" },
      { reason: " " }, { reason: "a" * 401 } ].each do |bad|
      post post_forum_ban_path(@entry), params: payload.merge(bad)
      assert_response :unprocessable_content
    end
    assert_empty ForumBan.all
    assert_empty ModerationEvent.all
    post post_forum_ban_path(@entry), params: payload.merge(duration: "ban", confirm_name: "Oak")
    assert_response :see_other
    assert_nil ForumBan.active.sole.expires_at
  end

  test "rechecks changed posts, revoked grants and peer protection on submission" do
    sign_in(@mod)
    data = payload
    @entry.update!(revision_number: 1)
    post post_forum_ban_path(@entry), params: data
    assert_response :conflict
    @team.memberships.create!(member: @writer)
    [@writer, @mod, @owner].each do |person|
      entry = @topic.posts.create!(member: person, body: "Welcome")
      post post_forum_ban_path(entry), params: payload.merge(revision: ForumBan.revision(entry))
      assert_response :forbidden
    end
    @team.memberships.find_by!(member: @writer).destroy!
    @grant.update!(can_moderate: false)
    post post_forum_ban_path(@entry), params: payload
    assert_response :forbidden
    assert_empty ForumBan.all
    assert_empty ModerationEvent.all
  end

  private

  def payload
    { duration: "15", reason: "Repeated junk links", revision: ForumBan.revision(@entry.reload) }
  end
end
