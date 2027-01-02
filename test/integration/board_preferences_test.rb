require "test_helper"

class BoardPreferencesTest < ActionDispatch::IntegrationTest
  setup do
    @settings = BoardSetting.current
    @settings.update!(name: "Pens & Paper", tagline: "Letter writers", time_zone: "Madrid",
      announcement: "Meeting on Friday\n<script>alert(1)</script>", topics_per_page: 1, posts_per_page: 2)
    @reader = create_member(name: "Maple", time_zone: "Tokyo")
    @forum = Category.create!(name: "Workshop").forums.create!(name: "Paper", description: "Projects")
    @topic = @forum.start_topic(@reader, "Fountain pens", "First post")
  end

  test "board identity and plain text announcement are public and optional" do
    get root_path
    assert_select "title", "Board index · Pens & Paper"
    assert_select ".banner small", "Letter writers"
    assert_equal @settings.announcement, css_select(".board-announcement p").sole.text
    assert_select ".board-announcement script", 0
    get forum_path(@forum)
    assert_select ".board-announcement", 0
    @settings.update!(tagline: "", announcement: "")
    get root_path
    assert_select ".banner small, .board-announcement", 0
    assert_select ".banner", text: "Pens & Paper"
  end

  test "guests see board times while members retain their own zone" do
    get topic_path(@topic)
    assert_select ".posthead time[title=Madrid]"
    sign_in(@reader)
    get topic_path(@topic)
    assert_select ".posthead time[title=Tokyo]"
  end

  test "unread and permanent links track page size changes without losing progress" do
    @topic.posts.create!(member: @reader, body: "Second")
    last = @topic.posts.create!(member: @reader, body: "Third")
    sign_in(@reader)
    get topic_path(@topic)
    assert_select "article", 2
    finish_reading(@topic, @topic.posts.limit(2))
    get unread_topic_path(@topic)
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{last.id}")
    get post_path(last)
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{last.id}")
    @settings.update!(posts_per_page: 1)
    get unread_topic_path(@topic)
    assert_redirected_to topic_path(@topic, page: 3, anchor: "post-#{last.id}")
    get post_path(last)
    assert_redirected_to topic_path(@topic, page: 3, anchor: "post-#{last.id}")
    follow_redirect!
    assert_select "article#post-#{last.id} .posthead a", "#3"
  end

  test "forum, recent, bookmark and subscription lists use the same page size" do
    other = @forum.start_topic(@reader, "Pencils", "Another post")
    [@topic, other].each do |topic|
      %w[bookmark subscription].each { |kind| TopicFollow.create!(member: @reader, topic: topic, kind: kind) }
    end
    sign_in(@reader)
    [forum_path(@forum), new_posts_path, bookmarks_path, subscriptions_path].each do |path|
      get path
      assert_select ".row.list", 1
      assert_select ".pages a[rel=next]"
    end
  end

  test "account mail uses the board name in the subject and plain text" do
    invite = Invitation.new(email: "new@example.org", inviter: @reader)
    [AccountMailer.registration(invite, "sample"), AccountMailer.recovery(@reader, "sample")].each do |message|
      assert_includes message.subject, @settings.name
      assert_includes message.body.decoded, @settings.name
    end
  end
end
