require "test_helper"

class ForumWatchesTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Maple")
    @reader = create_member(name: "River")
    @forum = Category.create!(name: "Club").forums.create!(name: "Plans")
  end

  test "watch and unwatch are personal and one new topic alert stays distinct from a mention" do
    put forum_watch_path(@forum)
    assert_redirected_to new_session_path
    sign_in(@reader)
    2.times { put forum_watch_path(@forum), params: { member_id: @author.id } }
    assert_equal @reader, ForumWatch.sole.member
    get forum_path(@forum)
    assert_select "button", text: "Stop watching"
    get subscriptions_path
    assert_select ".muted-forums a[href=?]", forum_path(@forum)

    topic = @forum.start_topic(@author, "Picnic", "New topic")
    Alert.publish_new_topic(topic.posts.first)
    assert_equal "new_topic", Alert.sole.reason
    assert_no_difference "Alert.count" do
      topic.posts.create!(member: @author, body: "Reply")
      @forum.start_topic(@reader, "My own topic", "Hello")
    end
    get alerts_path
    assert_select ".board-alert", /started/
    @forum.start_topic(@author, "Mentioned", "Hello @River")
    assert_equal "mention", Alert.last.reason
    put forum_mute_path(@forum)
    assert_no_difference "Alert.count" do
      @forum.start_topic(@author, "During mute", "Quiet")
    end
    assert_difference "Alert.count" do
      @forum.start_topic(@author, "Mention during mute", "Hi @River")
    end
    assert_equal "mention", Alert.last.reason
    delete forum_mute_path(@forum)
    delete forum_watch_path(@forum)
    assert_empty ForumWatch.all
    assert_no_difference "Alert.count" do
      @forum.start_topic(@author, "After unsubscribe", "Quiet")
    end
  end

  test "email delivery rechecks current watch, mute and forum access for new topics" do
    ForumWatch.create!(member: @reader, forum: @forum)
    AlertMail.configure(@reader, "hourly")
    @forum.start_topic(@author, "Initial", "Hello")
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:sent]
    assert_includes ActionMailer::Base.deliveries.sole.body.decoded, "1 new topic"

    @forum.start_topic(@author, "Unwatched", "Another")
    ForumWatch.delete_all
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:skipped]
    assert_equal 1, ActionMailer::Base.deliveries.count

    ForumWatch.create!(member: @reader, forum: @forum)
    @forum.start_topic(@author, "Private later", "Confidential")
    @forum.update!(access_mode: "staff")
    travel 2.hours
    assert_empty Alert.visible_to(@reader)
    assert_empty ForumWatch.forums_for(@reader)
    assert_equal 1, AlertDispatch.run[:skipped]
    assert_equal 1, ActionMailer::Base.deliveries.count
  end
end
