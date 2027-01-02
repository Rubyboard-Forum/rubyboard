require "test_helper"

class FollowingTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Maple")
    @reader = create_member(name: "river.stone")
    @other = create_member(name: "notified")
    @forum = Category.create!(name: "Club").forums.create!(name: "Planning")
    @topic = @forum.start_topic(@author, "Weekend plans", "Any suggestions?")
  end

  test "guests cannot read or alter private lists" do
    [alerts_path, subscriptions_path, bookmarks_path].each do |path|
      get path
      assert_redirected_to new_session_path
    end
    assert_no_difference "TopicFollow.count" do
      [topic_subscription_path(@topic), topic_bookmark_path(@topic)].each do |path|
        put path
        assert_redirected_to new_session_path
        delete path
        assert_redirected_to new_session_path
      end
      patch read_all_alerts_path
      assert_redirected_to new_session_path
    end
  end

  test "bookmarks are independent, silent and visible only to their owner" do
    sign_in(@reader)
    2.times { put topic_bookmark_path(@topic), params: { member_id: @author.id, kind: "subscription" } }
    assert_equal @reader, TopicFollow.sole.member
    assert_equal "bookmark", TopicFollow.sole.kind
    follow_redirect!
    assert_select ".topic-following button", text: "Remove bookmark"
    get bookmarks_path
    assert_select ".row a", text: @topic.title
    get subscriptions_path
    assert_select ".row", 0
    assert_no_difference "Alert.count" do
      @topic.posts.create!(member: @author, body: "A walk")
    end

    stranger = open_session
    stranger.sign_in(@other)
    stranger.get bookmarks_path, params: { member_id: @reader.id }
    stranger.assert_select ".row", 0
    stranger.delete topic_bookmark_path(@topic), params: { member_id: @reader.id }
    assert_equal @reader, TopicFollow.sole.member
    delete topic_bookmark_path(@topic)
    assert_empty TopicFollow.all
  end

  test "following and unfollowing use explicit states and never duplicate an alert" do
    sign_in(@reader)
    2.times { put topic_subscription_path(@topic), params: { page: 2 } }
    assert_redirected_to topic_path(@topic, page: 2)
    assert_equal "subscription", TopicFollow.sole.kind
    get subscriptions_path
    assert_select ".row a", text: @topic.title
    reply = @topic.posts.create!(member: @author, body: "Meet at the bridge")
    Alert.publish(reply)
    assert_equal "reply", Alert.sole.reason
    2.times { delete topic_subscription_path(@topic) }
    assert_empty TopicFollow.all
    assert_no_difference "Alert.count" do
      @topic.posts.create!(member: @author, body: "At noon")
    end
    assert_empty ActionMailer::Base.deliveries
  end

  test "case-insensitive repeated mentions win over reply alerts and skip self" do
    sign_in(@reader)
    put topic_subscription_path(@topic)
    entry = @topic.posts.create!(member: @author, body: "Hi @RIVER.stone, @maple, @river.stone.")
    assert_equal "mention", Alert.sole.reason
    assert_equal @reader, Alert.sole.member
    get alerts_path
    assert_select ".board-alert a[href=?]", post_path(entry), text: @topic.title
    assert_select ".board-alert", /mentioned you/
    assert_select "a[href=?]", alerts_path, text: "Alerts (1)"
    get post_path(entry)
    follow_redirect!
    assert_nil Alert.sole.read_at
    finish_reading(@topic, entry)
    assert_not_nil Alert.sole.read_at
    Alert.publish(entry)
    assert_not_nil Alert.sole.read_at
    entry.destroy!
    assert_empty Alert.all
  end

  test "quote, code, spoiler, link, email and handle-prefix text never trigger mentions" do
    samples = {
      "plain" => "> @notified\nme@notified example+test@notified @notified123 @@notified",
      "markdown" => "> @notified\n`@notified` [@notified](https://example.org) ||@notified||\n```\n@notified\n```",
      "bbcode" => "[quote=Maple]@notified[/quote] [code]@notified[/code] [spoiler]@notified[/spoiler]"
    }
    samples.each do |format, ignored|
      @topic.posts.create!(member: @author, body: "#{ignored}\nHello @river.stone!", markup: format)
    end
    assert_equal [@reader.id] * 3, Alert.pluck(:member_id)
  end

  test "mark all and opening a topic affect only the reader and visible page" do
    sign_in(@reader)
    9.times { @topic.posts.create!(member: @author, body: "No mention") }
    post = @topic.posts.create!(member: @author, body: "@river.stone @notified")
    get topic_path(@topic)
    assert_equal 2, Alert.unread.count
    patch read_all_alerts_path, params: { member_id: @other.id }
    assert_equal @other, Alert.unread.sole.member
    assert_equal post, Alert.unread.sole.post
    get alerts_path
    assert_select ".alert-new", 0
  end

  test "suspension excludes existing private lists and stops further delivery" do
    sign_in(@reader)
    put topic_subscription_path(@topic)
    @topic.posts.create!(member: @author, body: "First reply")
    assert_equal 1, Alert.visible_to(@reader).count
    @reader.update!(suspended_at: Time.current)
    assert_empty Alert.visible_to(@reader)
    assert_empty TopicFollow.topics_for(@reader, "subscription")
    get alerts_path
    assert_redirected_to new_session_path
    assert_no_difference "Alert.count" do
      @topic.posts.create!(member: @author, body: "Are you here, @river.stone?")
    end
  end

  test "rolling back a post also rolls back its notification" do
    assert_no_difference "Alert.count" do
      Post.transaction(requires_new: true) do
        @forum.start_topic(@author, "New plan", "Hi @river.stone")
        assert_equal "mention", Alert.sole.reason
        raise ActiveRecord::Rollback
      end
    end
  end

  test "a forum excluded from the visible set stops discovery and delivery" do
    sign_in(@reader)
    put topic_subscription_path(@topic)
    put topic_bookmark_path(@topic)
    @topic.posts.create!(member: @author, body: "Before the change")
    assert_equal 1, Alert.visible_to(@reader).unread.count

    # Apply an extra visibility constraint without changing the site's global policy.
    Forum.where.not(id: @forum.id).scoping do
      assert_empty Alert.visible_to(@reader)
      assert_empty TopicFollow.topics_for(@reader, "bookmark")
      assert_empty TopicFollow.topics_for(@reader, "subscription")
      assert_no_difference "Alert.count" do
        @topic.posts.create!(member: @author, body: "After the change @river.stone")
      end
    end
  end
end
