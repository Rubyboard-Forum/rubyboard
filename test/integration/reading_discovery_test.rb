require "test_helper"

class ReadingDiscoveryTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Fern")
    @writer = create_member(name: "Oak")
    @forum = Category.create!(name: "Club").forums.create!(name: "Trails")
    @topic = @forum.start_topic(@writer, "Walk planning", "The first route")
  end

  test "background requests do not consume unread posts or alerts" do
    post = @topic.posts.first
    alert = Alert.create!(member: @reader, post: post, reason: "mention")
    sign_in @reader
    %w[Sec-Purpose Purpose X-Moz].each do |header|
      get topic_path(@topic), headers: { header => "prefetch" }
      assert_response :success
      assert_empty @reader.read_marks
      assert_nil alert.reload.read_at
    end
    get topic_path(@topic), headers: { "Accept" => "*/*", "Sec-Fetch-Dest" => "empty" }
    assert_response :success
    assert_empty @reader.read_marks
    assert_nil alert.reload.read_at
    head topic_path(@topic)
    assert_response :success
    get topic_path(@topic), xhr: true
    assert_response :success
    assert_empty @reader.read_marks
    assert_nil alert.reload.read_at
    get topic_path(@topic), headers: { "Accept" => "*/*", "Sec-Fetch-Dest" => "document" }
    assert_empty @reader.read_marks
    assert_select "[data-reading-place=?]", topic_reading_place_path(@topic)
    finish_reading(@topic, post)
    assert_equal post.id, @reader.read_marks.sole.post_id
    assert alert.reload.read_at
  end

  test "long discussions have navigation at both ends and a member continuation link" do
    21.times { |i| @topic.posts.create!(member: @writer, body: "Route #{i}") }
    next_post = @topic.posts.offset(10).first
    sign_in @reader
    get topic_path(@topic)
    assert_select ".pages", 2
    assert_select "input#jump-page-top", 1
    assert_select "input#jump-page", 1
    assert_select "label[for=jump-page-top]", 1
    finish_reading(@topic, @topic.posts.limit(10))
    get topic_path(@topic)
    assert_select "a[href=?]", post_path(next_post), text: "Resume at #11"
    get topic_path(@topic, page: 3)
    assert_select "a.resume-post", text: "Resume at #11"
    finish_reading(@topic, @topic.posts.offset(10))
    get topic_path(@topic, page: 3)
    assert_select ".resume-post", count: 0
    guest = open_session
    guest.get topic_path(@topic)
    guest.assert_select ".pages", 2
    guest.assert_select ".resume-post", count: 0
  end

  test "unread and recent lists explain mutes and guests see recent topics" do
    guest = open_session
    guest.get new_posts_path
    guest.assert_select "p", /Recent topics are shown here/
    guest.assert_select "a[href=?]", new_session_path
    sign_in @reader
    put forum_mute_path(@forum)
    get new_posts_path
    assert_select "p", text: "Muted forums are excluded from this list."
    assert_select "p", text: "No unread topics in unmuted forums."
    get new_posts_path(view: "mine")
    assert_select "p", text: "Muted forums are excluded from this list.", count: 0
  end

  test "search shows matching context and follows ignore preferences" do
    post = @topic.posts.create!(member: @writer, subject: "Private subject",
      body: "a" * 300 + " mushroom trail")
    sign_in @reader
    get search_path(q: "mushroom")
    assert_select ".row a[href=?]", post_path(post)
    assert_select ".row a[href=?]", forum_path(@forum)
    assert_includes response.body, "mushroom trail"
    MemberIgnore.create!(member: @reader, ignored: @writer)
    get search_path(q: "mushroom")
    assert_select ".row", 1
    assert_includes response.body, "collapsed by your ignore preference"
    refute_includes response.body, "Private subject"
    refute_includes response.body, "mushroom trail"
    assert_select "a[href=?]", post_path(post, show_post: post.id), text: "Show once"
    get post_path(post, show_post: post.id)
    follow_redirect!
    assert_select ".post-subject", text: "Private subject"
    assert_includes response.body, "mushroom trail"
    @topic.update!(pinned: true)
    get search_path(q: "mushroom")
    assert_includes response.body, "mushroom trail"
  end

  test "search guidance, errors, and result counts use the reader language" do
    @reader.update!(locale: "es-ES")
    sign_in @reader
    get search_path(q: "route")
    assert_select "h2", /Resultados para.*1 mensaje/
    assert_includes response.body, "Deben coincidir todas las palabras"
    get search_path(q: "route", from: "2026-02-31")
    assert_select "[role=alert]", /AAAA-MM-DD/
    get topic_path(@topic)
    assert_select "[data-activity-label='Nuevas respuestas']", 1
  end

  test "search page jumps preserve filters and provide navigation above and below results" do
    PostSearch::PER_PAGE.times { @topic.posts.create!(member: @writer, body: "Route notes") }
    filters = { q: "route", author: @writer.name, forum_id: @forum.id }
    get search_path(filters)
    assert_select ".pages", 2
    assert_select ".pages a[rel=next][href=?]", search_path(filters.merge(page: 2)), count: 2
    assert_select "form.page-jump[action=?]", search_path, count: 2
    assert_select "form.page-jump input[name=q][value=route]", count: 2
    assert_select "input#jump-page-top", 1
    assert_select "input#jump-page", 1
    get search_path(filters.merge(page: 2))
    assert_select ".pages a[rel=prev][href=?]", search_path(filters.merge(page: 1)), count: 2
  end
end
