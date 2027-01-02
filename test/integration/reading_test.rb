require "test_helper"

class ReadingTest < ActionDispatch::IntegrationTest
  setup do
    @category = Category.create!(name: "Workshop")
    @forum = @category.forums.create!(name: "Making things", description: "Projects")
    @other = @category.forums.create!(name: "General", description: "Chat")
    @author = create_member(name: "Maple")
    @reader = create_member(name: "Ink")
    @topic = @forum.start_topic(@author, "Map of the hills", "A long walk")
  end

  test "a reader resumes a hundred post topic across devices and stale reads never rewind progress" do
    99.times { |i| @topic.posts.create!(member: @author, body: "Entry #{i + 2}") }
    ids = @topic.posts.reorder(:id).pluck(:id)
    sign_in(@reader)
    phone = open_session
    phone.sign_in(@reader)
    get forum_path(@forum)
    assert_select "a.first-unread[href=?][aria-label=?]", unread_topic_path(@topic), "First unread in #{@topic.title}" do
      assert_select ".pixel.unread"
      assert_select "svg[aria-hidden=true]"
    end
    assert_select ".subject strong a[href=?]", topic_path(@topic), text: @topic.title
    get unread_topic_path(@topic)
    assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{ids.first}")
    follow_redirect!
    assert_select "article", 10
    assert_select ".pages a[rel=next][href=?]", topic_path(@topic, page: 2)
    assert_select ".pages [aria-current=page]", "1"
    finish_reading(@topic, @topic.posts.limit(10))
    phone.get unread_topic_path(@topic)
    phone.assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{ids[10]}")
    phone.follow_redirect!
    phone.finish_reading(@topic, @topic.posts.offset(10).limit(10))
    get topic_path(@topic)
    finish_reading(@topic, @topic.posts.limit(10))
    assert_equal ids[19], @reader.read_marks.sole.post_id
    assert_equal ids.first, @topic.first_unread(@author).id
    get new_posts_path
    assert_select ".row .count", "99"
    assert_select ".row .subject a", text: "Maple"
    get topic_path(@topic, page: 10)
    finish_reading(@topic, @topic.posts.offset(90))
    assert_equal ids[19], @reader.read_marks.sole.post_id
    put through_topic_reading_place_path(@topic), params: { post_id: ids.last }
    get new_posts_path
    assert_select ".first-unread", 0
    phone.get unread_topic_path(@topic)
    phone.assert_redirected_to topic_path(@topic, page: 10, anchor: "post-#{ids.last}")
    extra = @topic.posts.create!(member: @author, body: "One more thing")
    phone.get unread_topic_path(@topic)
    phone.assert_redirected_to topic_path(@topic, page: 11, anchor: "post-#{extra.id}")
  end

  test "guests can follow a permanent link without recording progress" do
    entry = @topic.posts.first
    assert_no_difference "ReadMark.count" do
      get search_path(q: "walk")
      assert_select ".row a[href=?]", post_path(entry)
      get member_path(@author)
      assert_select ".row a[href=?]", post_path(entry)
      get post_path(entry)
      assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{entry.id}")
      follow_redirect!
      assert_select ".posthead a[href=?]", post_path(entry), text: "#1"
      get unread_topic_path(@topic)
      assert_redirected_to new_session_path
      get post_path(999999)
      assert_response :not_found
    end
  end

  test "permanent links survive a rename, first post removal, repagination and move" do
    original = @topic.posts.first
    10.times { @topic.posts.create!(member: @reader, body: "Reply") }
    post = @topic.posts.last
    saved = post_path(post)
    get saved
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{post.id}")
    @topic.update!(title: "New title")
    original.destroy!
    get post_path(original)
    assert_redirected_to topic_path(@topic)
    follow_redirect!
    assert_select "h1", "New title"
    assert_select ".notice", /removed/
    assert_not_includes response.body, "A long walk"
    get saved
    assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{post.id}")
    follow_redirect!
    assert_select "article#post-#{post.id}"
    destination = @other.start_topic(@author, "A different route", "Another walk")
    post.update!(topic: destination)
    get saved
    assert_redirected_to topic_path(destination, page: 1, anchor: "post-#{post.id}")
  end

  test "a topic without surviving posts is still readable and its old link resolves" do
    first = @topic.posts.first
    first.destroy!
    get forum_path(@forum)
    assert_select ".row .count", "0"
    get post_path(first)
    follow_redirect!
    assert_select "h1", @topic.title
    assert_select "article", 0
    sign_in(@reader)
    get unread_topic_path(@topic)
    assert_redirected_to topic_path(@topic)
  end

  test "nested forum totals, recent activity and unread flags propagate to the board" do
    child = @category.forums.create!(name: "Maps", parent: @forum, description: "Charts")
    leaf = @category.forums.create!(name: "Trails", parent: child, description: "Paths")
    topic = leaf.start_topic(@author, "Woodland", "Follow the stream")
    post = topic.posts.create!(member: @reader, body: "Great")
    sign_in(@reader)
    get topic_path(@topic)
    finish_reading(@topic, @topic.posts)
    get root_path
    assert_select ".row.grid", 2
    assert_select ".subforums a.has-new[href=?]", forum_path(child)
    assert_select ".row.grid:first-of-type .subject .unread", 1
    assert_select ".row.grid:first-of-type .count", text: /2 topics/
    assert_select ".row.grid:first-of-type .count", text: /3 posts/
    assert_select ".last a[href=?]", post_path(post)
    assert_select ".stats b", text: "3", count: 1
    get forum_path(@forum)
    assert_select ".row.grid", 1
    assert_select ".subforums a[href=?]", forum_path(leaf)
    assert_select ".row.list", 1
    get topic_path(topic)
    assert_equal ["Board index", "Making things", "Maps", "Trails"], css_select(".trail > a").map(&:text)
    finish_reading(topic, topic.posts)
    get root_path
    assert_select ".unread", 0
    assert_select ".subforums .has-new", 0
  end

  test "only an owner may create and move subforums and cycles are rejected" do
    sign_in(create_member(name: "Owner", role: "owner"))
    get new_forum_subforum_path(@forum)
    assert_response :success
    post forum_subforums_path(@forum), params: { forum: { name: "Maps", description: "Paper", parent_id: @other.id } }
    child = Forum.find_by!(name: "Maps")
    assert_equal @forum, child.parent
    assert_equal @category, child.category
    assert_redirected_to child
    get edit_forum_path(child)
    assert_select "option[selected][value=?]", @forum.id.to_s
    foreign = Category.create!(name: "Elsewhere").forums.create!(name: "Travel", description: "Holidays")
    [child, foreign].each do |parent|
      patch forum_path(@forum), params: { forum: { parent_id: parent.id } }
      assert_response 422
      assert_select ".alert"
      assert_nil @forum.reload.parent_id
    end
    patch forum_path(child), params: { forum: { parent_id: child.id } }
    assert_response 422
    patch forum_path(child), params: { forum: { name: "Paper maps", parent_id: @other.id } }
    assert_redirected_to child
    assert_equal @other, child.reload.parent
    assert_equal "Paper maps", child.name
    patch forum_path(child), params: { forum: { parent_id: "" } }
    assert_nil child.reload.parent_id
  end

  test "guests and regular members cannot change forum structure or pin topics" do
    visitor = open_session
    sign_in(@reader)
    [self, visitor].each do |client|
      expected = client == visitor ? :see_other : :forbidden
      client.get forum_path(@forum)
      client.assert_select ".staff-links", 0
      client.get edit_forum_path(@forum)
      client.assert_response expected
      client.patch forum_path(@forum), params: { forum: { name: "Changed" } }
      client.assert_response expected
      client.post forum_subforums_path(@forum), params: { forum: { name: "Not me", description: "No" } }
      client.assert_response expected
      client.get edit_topic_path(@topic)
      client.assert_response expected
      client.patch topic_path(@topic), params: { title: "Changed", reason: "Update topic placement and replies", pin_scope: "board" }
      client.assert_response expected
    end
    assert_equal 2, Forum.count
    assert_equal "Making things", @forum.reload.name
    assert_equal "none", @topic.reload.pin_scope
  end

  test "owner pin scope is explicit, never duplicates a topic or changes its activity" do
    sign_in(create_member(name: "Owner", role: "owner"))
    @forum.start_topic(@author, "Newer", "A post")
    @other.start_topic(@author, "Other news", "Elsewhere")
    original = @topic.reload.updated_at
    get edit_topic_path(@topic)
    assert_select "select[name=pin_scope]"
    patch topic_path(@topic), params: { title: "Club news", reason: "Update topic placement and replies", pin_scope: "forum", locked: true }
    assert_redirected_to @topic
    assert_not @topic.reload.locked?
    get forum_path(@forum)
    assert_equal "Club news", css_select(".subject strong a").first.text
    get forum_path(@other)
    assert_select ".subject strong a", text: "Club news", count: 0
    patch topic_path(@topic), params: { title: "Club news", reason: "Update topic placement and replies", pin_scope: "board" }
    [@forum, @other].each do |forum|
      get forum_path(forum)
      assert_equal "Club news", css_select(".subject strong a").first.text
      assert_select ".subject strong a", text: "Club news", count: 1
    end
    get root_path
    assert_select ".row.grid:last-of-type .count", text: /1 topics/
    patch topic_path(@topic), params: { title: "Club news", reason: "Update topic placement and replies", pin_scope: "none" }
    assert_equal original, @topic.reload.updated_at
    assert_equal "none", @topic.pin_scope
    patch topic_path(@topic), params: { title: " ", reason: "Update topic placement and replies", pin_scope: "board" }
    assert_response 422
    assert_not @topic.reload.pinned?
  end

  test "lists use bounded queries and numbered pages as forums and topics grow" do
    sign_in(@reader)
    get root_path
    get forum_path(@forum)
    counts = [root_path, forum_path(@forum)].map { |path| query_count(path) }
    35.times do |index|
      @forum.start_topic(@author, "Route #{index}", "Look here")
      @category.forums.create!(name: "Branch #{index}", description: "Test")
    end
    [root_path, forum_path(@forum)].each_with_index do |path, index|
      assert_operator query_count(path), :<=, counts[index] + 1
    end
    assert_select ".row.list", 30
    assert_select ".pages a[rel=next][href=?]", forum_path(@forum, page: 2)
    get forum_path(@forum, page: 2)
    assert_select ".row.list", 6
    get new_posts_path(page: 2)
    assert_select ".row.list", 6
    assert_select ".pages a[rel=prev][href=?]", new_posts_path(page: 1)
  end

  private

  def query_count(path)
    count = 0
    listener = lambda do |*args|
      event = args.last
      count += 1 if event[:sql].match?(/\ASELECT/i) && event[:name] != "SCHEMA"
    end
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { get path }
    assert_response :success
    count
  end
end
