require "test_helper"

class TopicFeedTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Fern")
    @writer = create_member(name: "Oak")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = @forum.start_topic(@writer, "Summer camp", "The dates are ready")
    @other = @forum.category.forums.create!(name: "Trails")
    @walk = @other.start_topic(@reader, "River path", "See you on Saturday")
    @hidden = @forum.category.forums.create!(name: "Staff", access_mode: "staff")
    @hidden.start_topic(@reader, "Staff secret", "Private")
    sign_in @reader
  end

  test "forum catch-up leaves subforums, unrelated announcements and other people alone" do
    child = @forum.category.forums.create!(name: "Events", parent: @forum)
    child.start_topic(@writer, "Next event", "Sunday")
    @walk.update!(pinned: true, board_pin: true)
    get forum_path(@forum)
    assert_select "form[action=?]", mark_read_forum_path(@forum)
    post mark_read_forum_path(@forum)
    assert_redirected_to @forum
    assert_equal @topic.posts.last.id, @reader.read_marks.sole.post_id
    assert_empty @writer.read_marks
    post mark_read_forum_path(@hidden)
    assert_response :not_found
    assert_equal 1, @reader.read_marks.count
    update = @topic.posts.create!(member: @writer, body: "A change")
    assert_equal update, @topic.first_unread(@reader)
  end

  test "recent includes read topics, mine includes muted discussions but respects access" do
    get topic_path(@topic)
    finish_reading(@topic, @topic.posts)
    put forum_mute_path(@other)
    get new_posts_path
    assert_select ".row.list", count: 0
    get new_posts_path(view: "recent")
    assert_select ".row.list a[href=?]", topic_path(@topic)
    assert_not_includes response.body, "River path"
    get new_posts_path(view: "mine")
    assert_select ".row.list a[href=?]", topic_path(@walk)
    assert_not_includes response.body, "Summer camp"
    assert_not_includes response.body, "Staff secret"

    @topic.posts.create!(member: @reader, body: "I'm coming")
    BoardSetting.current.update!(topics_per_page: 1)
    get new_posts_path(view: "mine")
    assert_select ".page-jump input[name=view][value=mine]"
    assert_select ".pages a[rel=next][href=?]", new_posts_path(view: "mine", page: 2)
    get new_posts_path(view: "mine", page: 2)
    assert_select ".row.list a[href=?]", topic_path(@walk)
    guest = open_session
    guest.get new_posts_path(view: "mine")
    guest.assert_select ".feed-links", count: 0
    guest.assert_select "h1", "New posts"
  end

  test "read-only visitors can draft and review a poll but cannot vote or publish" do
    Poll.create!(member: @writer, topic: @topic, question: "Day?", options: %w[Saturday Sunday])
    BoardSetting.current.update!(read_only: true)
    get topic_path(@topic)
    assert_select ".topic-actions a", "Write draft"
    assert_select ".poll input[type=radio], #composer button[value=publish]", count: 0
    assert_select "#composer button[value=save]"
    get member_path(@writer)
    assert_select ".profile-message", count: 0
    guest = open_session
    guest.get new_registration_path
    guest.assert_select "main", /Registration is paused/
    guest.assert_select "main form", count: 0
  end

  test "first post review explains the next step and preserves draft access while pending" do
    newcomer = create_member(name: "Newcomer")
    BoardSetting.current.update!(review_first_post: true)
    session = open_session
    session.sign_in(newcomer)
    session.get topic_path(@topic)
    session.assert_select "#composer button[value=publish]", "Send for review"
    session.assert_select ".post-pm", count: 0
    session.assert_select "#composer input[type=file]", count: 1
    session.post topic_posts_path(@topic), params: { body: "Count me in", submission_key: SecureRandom.uuid }
    session.assert_redirected_to my_submissions_path
    session.get topic_path(@topic)
    session.assert_select ".review-hint a[href=?]", my_submissions_path
    session.assert_select "#composer button[value=publish]", count: 0
    session.assert_select "#composer button[value=save]"
    session.get new_conversation_path(recipient_id: @writer.id)
    session.assert_select ".mailbox textarea", count: 0
    session.get conversations_path
    session.assert_select ".mailbox a[href=?]", new_conversation_path, count: 0
    session.post topic_posts_path(@topic), params: { intent: "save", body: "Another thought", submission_key: SecureRandom.uuid }
    assert_equal "Another thought", Draft.where(member: newcomer).sole.body
  end

  test "unread alerts exclude read and restricted items" do
    Alert.create!(member: @reader, post: @topic.posts.first, reason: "mention")
    Alert.create!(member: @reader, post: @walk.posts.first, reason: "reply", read_at: Time.current)
    Alert.create!(member: @reader, post: @hidden.posts.first, reason: "reply")
    get alerts_path(unread: 1)
    assert_select ".board-alert", count: 1
    assert_not_includes response.body, "Staff secret"
    get topic_path(@topic)
    assert_predicate Alert.find_by!(member: @reader, post: @topic.posts.first).read_at, :nil?
    finish_reading(@topic, @topic.posts)
    get alerts_path(unread: 1)
    assert_select ".board-alert", count: 0
    assert_select "main", /read all your alerts/
  end
end
