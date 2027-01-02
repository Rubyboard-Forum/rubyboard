require "test_helper"

class ReadingPlaceTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Sol")
    @reader = create_member(name: "Audrey")
    @forum = Category.create!(name: "Club").forums.create!(name: "Photography")
    @topic = @forum.start_topic(@author, "Darkroom timer", "My timer stopped")
    @opener = @topic.posts.first
    @a, @b, @c = ["The hidden switch", "Check the back", "A different timer"].map do |text|
      @topic.posts.create!(member: @author, body: text)
    end
  end

  test "only consecutive visible posts move the cursor and unrelated alerts stay unread" do
    alerts = [@a, @b, @c].map { |post| Alert.create!(member: @reader, post: post, reason: "mention") }
    sign_in @reader
    get topic_path(@topic)
    assert_empty @reader.read_marks
    finish_reading(@topic, [@opener, @a, @c])
    assert_equal @b, @topic.first_unread(@reader)
    assert_equal [alerts[1]], Alert.unread
    finish_reading(@topic, @c)
    assert_equal @b, @topic.first_unread(@reader)
    finish_reading(@topic, [@b, @c])
    assert_nil @topic.first_unread(@reader)
    assert_empty Alert.unread
    put unread_topic_reading_place_path(@topic), params: { post_id: @b.id }
    assert_redirected_to @forum
    assert_equal @b, @topic.first_unread(@reader)
    finish_reading(@topic, [@b, @c])
    assert_equal @b, @topic.first_unread(@reader), "The old tab must not undo the rewind"
    finish_reading(@topic, @b, revision: 1)
    assert_equal @c, @topic.first_unread(@reader)
    put unread_topic_reading_place_path(@topic), params: { post_id: @opener.id }
    assert_equal @opener, @topic.first_unread(@reader)
  end

  test "a manual reading mark needs one complete post number" do
    sign_in @reader
    [[@b.id], "#{@b.id}-oops", nil].each do |bad_id|
      put through_topic_reading_place_path(@topic), params: { post_id: bad_id }
      assert_response :not_found
    end
    assert_empty @reader.read_marks
  end

  test "saved posts are private, follow post links, stay hidden if inaccessible, and can be removed" do
    sign_in @reader
    2.times { put saved_post_path(@b), as: :json }
    assert_equal true, response.parsed_body.fetch("saved")
    assert_equal @reader, SavedPost.sole.member
    staff = open_session
    staff.sign_in @author
    staff.get saved_posts_path
    staff.assert_select ".row", count: 0

    other = @forum.start_topic(@author, "Repairs", "Start")
    @b.update!(topic: other)
    get saved_posts_path
    assert_select ".row a[href=?]", post_path(@b), text: "Repairs"
    @b.update_columns(removed_at: Time.current)
    get saved_posts_path
    assert_select ".row", count: 0
    @b.update_columns(removed_at: nil)
    @forum.update!(access_mode: "staff")
    get saved_posts_path
    assert_select ".row", count: 0
    put saved_post_path(@b)
    assert_response :not_found
    put through_topic_reading_place_path(other), params: { post_id: @b.id }
    assert_response :not_found
    @forum.update!(access_mode: "public")
    delete saved_post_path(@b), as: :json
    assert_equal false, response.parsed_body.fetch("saved")
    assert_empty SavedPost.all
  end

  test "a bookmark made on page three keeps the target after repagination" do
    19.times { @topic.posts.create!(member: @author, body: "next") }
    sign_in @reader
    put topic_bookmark_path(@topic), params: { page: 3 }
    anchor = @topic.posts.offset(20).first
    get bookmarks_path
    assert_select ".subject strong a[href=?]", post_path(anchor)
    BoardSetting.current.update!(posts_per_page: 50)
    get post_path(anchor)
    assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{anchor.id}")
    anchor.update_columns(removed_at: Time.current)
    get bookmarks_path
    assert_select ".subject strong a[href=?]", topic_path(@topic)
  end

  test "global titles lead to the opener once and topic search matches post text alone" do
    23.times { @topic.posts.create!(member: @author, body: "Another suggestion") }
    assert_equal 2, PostSearch.new(nil, q: "timer").count
    assert_equal 1, PostSearch.new(nil, q: "timer", view: "topics").count
    assert_equal [@c.id], PostSearch.new(nil, q: "timer", view: "topics").posts.ids
    get search_path(q: "darkroom", topic_id: @topic.id)
    assert_select ".row", 0
    get search_path(q: "hidden switch", topic_id: @topic.id), as: :json
    assert_equal [post_path(@a)], response.parsed_body.fetch("matches").pluck("path")
    @forum.update!(access_mode: "staff")
    get search_path(q: "hidden switch", topic_id: @topic.id), as: :json
    assert_response :not_found
  end

  test "visiting a private or unrelated post cannot set a reading position" do
    sign_in @reader
    other = @forum.start_topic(@author, "Unrelated", "hello")
    put unread_topic_reading_place_path(@topic), params: { post_id: other.posts.first.id }
    assert_response :not_found
    patch topic_reading_place_path(@topic), params: { posts: ["1x"], revision: "0" }, as: :json
    assert_response :bad_request
    finish_reading(@topic, other.posts.first)
    assert_empty @reader.read_marks
  end
end
