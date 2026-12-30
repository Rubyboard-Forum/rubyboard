require "test_helper"

class ForumPrivacyTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Reader")
    @category = Category.create!(name: "Community")
    @public = @category.forums.create!(name: "Hall")
    @open_topic = @public.start_topic(@owner, "Public walk", "Quartz by the river")
    @group = Group.create!(name: "Internal council")
    @private = @category.forums.create!(name: "Secret room", parent: @public, access_mode: "groups")
    @grant = @private.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true,
      can_create_topic: true, can_reply: true, can_edit: true)
    @topic = @private.start_topic(@owner, "Private ledger", "Quartz at the lighthouse")
    @topic.update!(pinned: true, board_pin: true)
    @entry = @topic.posts.first
  end

  test "a hidden forum contributes nothing to the index, directory, search or board announcements" do
    hidden = Category.create!(name: "Staff business")
    staff = hidden.forums.create!(name: "Weekly review", access_mode: "staff")
    staff.start_topic(@owner, "Minutes", "Quartz in the hills")
    Category.create!(name: "Empty hall")
    get root_path
    assert_select "summary strong", text: "Empty hall"
    assert_select "summary strong", text: hidden.name, count: 0
    assert_select ".row.grid", 1
    assert_select ".row.grid .count", text: "1 topics"
    assert_select ".row.grid .count", text: "1 posts"
    assert_select ".stats b", text: "1", count: 2
    assert_select ".last a[href=?]", post_path(@open_topic.posts.first)
    get forum_path(@public)
    assert_select "h2.bar", text: "Subforums", count: 0
    assert_select ".row.list", 1
    assert_select "a[href=?]", topic_path(@topic), count: 0
    get new_posts_path
    assert_select ".row.list", 1
    get members_path
    assert_select ".subject", text: /Host.*1 post/m
    get member_path(@owner)
    assert_select ".row", 1
    assert_select ".row a[href=?]", post_path(@open_topic.posts.first)
    get search_path(q: "quartz")
    assert_select ".row", 1
    assert_select "select option", 2
    get search_path(forum_id: @private.id, author: @owner.name)
    assert_select ".row", 0
    assert_select "h2", /0 posts/
    get topic_path(@open_topic)
    assert_select "aside", text: /Posts: 1/
    sign_in(@owner)
    get root_path
    assert_select "summary strong", text: hidden.name
    assert_select ".subforums a[href=?]", forum_path(@private)
    get forum_path(@public)
    assert_select ".row.list a[href=?]", topic_path(@topic)
  end

  test "a listing-only grant shows a name without links, activity or children" do
    room = @category.forums.create!(name: "Reading room", description: "Hidden note", access_mode: "public")
    @private.update!(access_mode: "public")
    %w[guests members].each do |audience|
      [room, @private].each { |forum| forum.forum_grants.create!(audience: audience, can_view: true) }
    end
    room.start_topic(@owner, "Room plans", "The minutes")
    [nil, @reader].each do |reader|
      sign_in(reader) if reader
      get root_path
      assert_select ".subject strong", text: room.name
      assert_select ".subforums span", /Secret room/
      assert_select ".row.grid .count", 2
      assert_select ".row.grid .last", 1
      assert_select "a[href=?]", forum_path(room), count: 0
      assert_select "a[href=?]", forum_path(@private), count: 0
      assert_not_includes response.body, "Hidden note"
      assert_not_includes response.body, "Room plans"
      get forum_path(@public)
      assert_select ".subject strong", text: @private.name
      assert_select ".row.grid .count", 0
      assert_not_includes response.body, @topic.title
      get search_path
      assert_select "select option", 2
      get forum_path(room)
      assert_response :not_found
      get topic_path(@topic)
      assert_response :not_found
    end
  end

  test "revoking membership protects both original and removed permalinks and inherited descendants" do
    child = @category.forums.create!(parent: @private, name: "Inner room", access_mode: "public")
    nested = child.start_topic(@owner, "Details", "Never public")
    removed = @topic.posts.create!(member: @owner, body: "Temporary")
    removed.destroy!
    access = Membership.create!(member: @reader, group: @group)
    sign_in(@reader)
    get forum_path(child)
    assert_response :success
    get post_path(removed)
    assert_redirected_to topic_path(@topic)
    access.destroy!
    [forum_path(@private), forum_path(child), topic_path(nested), topic_path(@topic),
      unread_topic_path(@topic), post_path(@entry), post_path(removed)].each do |path|
      get path
      assert_response :not_found
      assert_nil response.headers["Location"]
    end
    get new_posts_path
    assert_select ".row.list", 1
    post mark_read_path
    assert_equal [@open_topic.id], @reader.read_marks.pluck(:topic_id)
    get root_path
    assert_select ".unread", 0
    assert_select ".subforums", 0
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "cached search matches, private lists, existing alerts and new mentions follow current access" do
    access = Membership.create!(member: @reader, group: @group)
    sign_in(@reader)
    put topic_subscription_path(@topic)
    put topic_bookmark_path(@topic)
    @topic.posts.create!(member: @owner, body: "Hello @Reader")
    get search_path(q: "lighthouse")
    assert_select ".row", 1
    [alerts_path, subscriptions_path, bookmarks_path].each do |path|
      get path
      assert_includes response.body, @topic.title
    end
    access.destroy!
    assert_no_difference "Alert.count" do
      @topic.posts.create!(member: @owner, body: "Again @Reader")
      @topic.posts.create!(member: @owner, body: "Subscription only")
    end
    [root_path, search_path(q: "lighthouse"), alerts_path, subscriptions_path, bookmarks_path,
      member_path(@owner), forum_path(@public)].each do |path|
      get path
      assert_response :success
      assert_select ".alert-badge", 0
      assert_not_includes response.body, @topic.title
      assert_not_includes response.body, @private.name
      assert_not_includes response.body, @group.name
    end
    patch read_all_alerts_path
    assert_nil Alert.sole.read_at
    put topic_bookmark_path(@topic)
    assert_response :not_found
    delete topic_subscription_path(@topic)
    assert_response :not_found
    assert_equal 2, TopicFollow.count
  end

  test "read-only members can copy old drafts and losing read access hides both draft destinations" do
    access = Membership.create!(member: @reader, group: @group)
    sign_in(@reader)
    post forum_topics_path(@private), params: { intent: "save", submission_key: SecureRandom.uuid,
      body_title: "Unpublished plans", body: "Private outline" }
    post topic_posts_path(@topic), params: { intent: "save", submission_key: SecureRandom.uuid, body: "Private reply" }
    assert_equal 2, Draft.count
    @grant.update!(can_create_topic: false, can_reply: false)
    get forum_path(@private)
    assert_select "a[href=?]", new_forum_topic_path(@private), count: 0
    get drafts_path
    assert_select ".row", 2
    assert_select "a[href=?]", new_forum_topic_path(@private), count: 0
    assert_includes response.body, "Private reply"
    access.destroy!
    get drafts_path
    assert_select ".row", 0
    assert_not_includes response.body, "Unpublished plans"
    assert_not_includes response.body, @topic.title
    assert_not_includes response.body, "Private reply"
    Draft.all.each do |draft|
      delete draft_path(draft), params: { draft_version: draft.version }
      assert_response :not_found
    end
    assert_equal 2, Draft.count
  end

  test "a public badge never publishes the internal group name or exposes private activity" do
    @group.members << @owner
    [members_path, member_path(@owner)].each do |path|
      get path
      assert_not_includes response.body, @group.name
      assert_select ".member-badge", 0
    end
    @group.update!(badge: "Contributor", color: "#cc9966")
    [members_path, member_path(@owner)].each do |path|
      get path
      assert_not_includes response.body, @group.name
      assert_select ".member-badge", text: "Contributor"
      assert_select ".member-badge path[fill=?]", "#cc9966"
      assert_not_includes response.body, @topic.title
    end
  end
end
