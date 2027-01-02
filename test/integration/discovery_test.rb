require "test_helper"

class DiscoveryTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Rowan")
    @reader = create_member(name: "Leaf")
    @forum = Category.create!(name: "Club").forums.create!(name: "Cameras")
    @child = @forum.category.forums.create!(parent: @forum, name: "Lenses")
    @topic = @forum.start_topic(@writer, "Summer camp", "A film camera")
    @other = @child.start_topic(@writer, "Wide lens", "Another film camera")
    @filters = { name: "Photography tips", q: "film", author: "Rowan", forum_id: @forum.id.to_s,
      from: Date.yesterday.iso8601, to: Date.tomorrow.iso8601 }
  end

  test "guest controls stay hidden and private mutations require sign in" do
    get search_path(q: "film")
    assert_select "a[href=?]", saved_searches_path, count: 0
    assert_select "form[action=?]", saved_searches_path, count: 0
    get forum_path(@forum)
    assert_select "form[action=?]", forum_mute_path(@forum), count: 0

    assert_no_difference %w[SavedSearch.count ForumMute.count] do
      get saved_searches_path
      assert_redirected_to new_session_path
      get saved_search_path(1)
      assert_redirected_to new_session_path
      delete saved_search_path(1)
      assert_redirected_to new_session_path
      save_search
      assert_redirected_to new_session_path
      put forum_mute_path(@forum)
      assert_redirected_to new_session_path
      delete forum_mute_path(@forum)
      assert_redirected_to new_session_path
    end
  end

  test "saving captures the filters and name privately and reruns the current search without a cached result" do
    sign_in @reader
    get search_path(@filters.except(:name))
    assert_select ".save-search form[action=?]", saved_searches_path do
      assert_select "input[name='saved_search[q]'][value='film']"
      assert_select "input[name='saved_search[forum_id]'][value=?]", @forum.id.to_s
      assert_select "input[name='saved_search[name]'][required]"
    end
    2.times { save_search(member_id: @owner.id, page: "999", return_to: "https://example.test/") }
    saved = SavedSearch.sole
    assert_redirected_to saved_search_path(saved)
    assert_equal @reader, saved.member
    assert_equal @filters.except(:name), saved.filters
    refute_includes saved.criteria_before_type_cast, "film"
    refute_includes saved.name_before_type_cast, @filters[:name]
    get saved_searches_path
    assert_select "a[href=?]", saved_search_path(saved), text: @filters[:name]
    get saved_search_path(saved), params: { q: "nothing", forum_id: @child.id }
    assert_select ".row", 1
    assert_select ".row strong a", text: @topic.title
    assert_select ".saved-search-name strong", text: @filters[:name]
    assert_select "option[selected][value=?]", @forum.id.to_s
    assert_select "input#keywords[value='film']"
    assert_select ".save-search", 0
    assert_equal "no-store", response.headers["Cache-Control"]

    PostSearch::PER_PAGE.times { @topic.posts.create!(member: @writer, body: "Film test") }
    get saved_search_path(saved)
    assert_select ".row", PostSearch::PER_PAGE
    assert_select "a[rel=next][href=?]", saved_search_path(saved, page: 2)
    get saved_search_path(saved, page: 2)
    assert_select ".row", 1
    assert_select "a[rel=prev][href=?]", saved_search_path(saved, page: 1)
    assert_empty @reader.read_marks
    delete saved_search_path(saved)
    assert_redirected_to saved_searches_path
    assert_empty SavedSearch.all
  end

  test "even owners cannot read, delete or obtain another member's saved criteria" do
    sign_in @reader
    save_search
    saved = SavedSearch.sole
    staff = open_session
    staff.sign_in @owner
    staff.get saved_searches_path, params: { member_id: @reader.id }
    staff.assert_select ".saved-search", count: 0
    staff.get saved_search_path(saved)
    staff.assert_response :not_found
    staff.refute_includes staff.response.body, saved.name
    staff.delete saved_search_path(saved)
    staff.assert_response :not_found
    assert_equal saved, SavedSearch.sole
  end

  test "losing forum access hides the label and filters, allows deletion and restricts broader searches" do
    sign_in @reader
    save_search
    targeted = SavedSearch.sole
    save_search(name: "All film", forum_id: "")
    broad = SavedSearch.last
    @forum.update!(access_mode: "staff")
    get saved_searches_path
    assert_includes response.body, "Search unavailable"
    refute_includes response.body, targeted.name
    refute_includes response.body, @forum.name
    get saved_search_path(targeted)
    assert_response :not_found
    get saved_search_path(broad)
    assert_response :success
    assert_select ".row", 0
    refute_includes response.body, @topic.title
    refute_includes response.body, @other.title
    save_search(name: "Forged")
    assert_response :not_found
    delete saved_search_path(targeted)
    assert_equal broad, SavedSearch.sole
  end

  test "empty, malformed, duplicate and excessive saved searches do not replace an earlier one" do
    sign_in @reader
    save_search
    assert_no_difference "SavedSearch.count" do
      save_search(name: "photography TIPS", q: "other")
      assert_response :unprocessable_content
      assert_select ".save-search[open]"
      save_search(name: " ")
      assert_response :unprocessable_content
      save_search(name: "x" * 49)
      assert_response :unprocessable_content
      save_search(name: "Dates", from: "2026-02-31")
      assert_response :unprocessable_content
      save_search(name: "Oversize", q: "x" * 101)
      assert_response :unprocessable_content
      save_search(name: "Malformed", forum_id: ["1"])
      assert_response :unprocessable_content
      save_search(name: "Not a forum", forum_id: "1abc")
      assert_response :not_found
      post saved_searches_path, params: { saved_search: { name: "Empty" } }
      assert_response :unprocessable_content
      stub_const(SavedSearch, :LIMIT, 1) do
        save_search(name: "Past the limit")
        assert_response :unprocessable_content
      end
    end
    assert_equal @filters.except(:name), SavedSearch.sole.filters
  end

  test "a forum mute leaves children, other people, bookmarks, first unread and direct reads alone" do
    sign_in @reader
    put topic_bookmark_path(@topic)
    put topic_subscription_path(@topic)
    put topic_subscription_path(@other)
    get forum_path(@forum)
    assert_select "form[action=?] button", forum_mute_path(@forum), text: "Mute forum"
    2.times { put forum_mute_path(@forum), params: { member_id: @owner.id } }
    assert_redirected_to forum_path(@forum)
    assert_equal @reader, ForumMute.sole.member
    get new_posts_path
    assert_select ".row a[href=?]", topic_path(@topic), count: 0
    assert_select ".row a[href=?]", topic_path(@other)
    get forum_path(@forum)
    assert_select "form[action=?] button", forum_mute_path(@forum), text: "Unmute forum"
    assert_select "a.first-unread[href=?]", unread_topic_path(@topic)
    get search_path(q: "film")
    assert_select ".row", 2
    get bookmarks_path
    assert_select ".row a[href=?]", topic_path(@topic)
    get subscriptions_path
    assert_select ".row a[href=?]", topic_path(@topic)
    assert_empty @reader.read_marks

    other = open_session
    other.sign_in @writer
    other.delete forum_mute_path(@forum), params: { member_id: @reader.id }
    assert_equal @reader, ForumMute.sole.member
    other.get new_posts_path
    other.assert_select ".row a[href=?]", topic_path(@topic)
    get topic_path(@topic)
    assert_response :success
    finish_reading(@topic, @topic.posts)
    assert_equal @topic.posts.first.id, @reader.read_marks.sole.post_id
    @topic.posts.create!(member: @writer, body: "More news")
    assert_empty Alert.all
    @other.posts.create!(member: @writer, body: "Child forum")
    assert_equal "reply", Alert.sole.reason
    2.times { delete forum_mute_path(@forum) }
    assert_empty ForumMute.all
    get new_posts_path
    assert_select ".row a[href=?]", topic_path(@topic)
    assert_equal 1, Alert.count
    @topic.posts.create!(member: @writer, body: "News after unmuting")
    assert_equal 2, Alert.count
  end

  test "muting suppresses new reply alerts and queued reply mail while mentions still arrive" do
    sign_in @reader
    put topic_subscription_path(@topic)
    AlertMail.configure(@reader, "hourly")
    @topic.posts.create!(member: @writer, body: "Before mute")
    put forum_mute_path(@forum)
    @topic.posts.create!(member: @writer, body: "No new alert")
    assert_equal 1, Alert.count
    @topic.posts.create!(member: @writer, body: "Hello @Leaf")
    assert_equal "mention", Alert.last.reason
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:sent]
    text = ActionMailer::Base.deliveries.sole.body.decoded
    assert_includes text, "1 mention"
    refute_includes text, "reply"
    assert_equal 2, Alert.visible_to(@reader).count
  end

  test "a mute follows the current forum of a moved topic and requires read access" do
    sign_in @reader
    put topic_subscription_path(@topic)
    put forum_mute_path(@forum)
    @topic.update!(forum: @child)
    @topic.posts.create!(member: @writer, body: "Moved")
    assert_equal @reader, Alert.sole.member
    @forum.update!(access_mode: "staff")
    delete forum_mute_path(@forum)
    assert_response :not_found
    put forum_mute_path(@child)
    assert_response :not_found
    assert_equal @forum, ForumMute.sole.forum
  end

  private

  def save_search(**extra)
    post saved_searches_path, params: { saved_search: @filters.merge(extra) }
  end
end
