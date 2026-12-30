require "test_helper"

class InboxPreferencesTest < ActionDispatch::IntegrationTest
  setup do
    @sender = create_member(name: "Maple")
    @reader = create_member(name: "River")
    @other = create_member(name: "Birch")
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @message = PrivateMessage.deliver!(@sender, @reader.id, body: "Original private message", key: SecureRandom.hex(16))
  end

  test "archive hides only the reader's conversation and a new message reopens it" do
    sign_in(@reader)
    get conversation_path(@sender)
    assert_select "button", text: "Archive conversation"
    put conversation_archive_path(@sender)
    assert_redirected_to conversations_path
    get conversations_path
    assert_select ".mailbox .row", count: 0
    get conversations_path(archived: 1)
    assert_select ".mailbox .row", count: 1
    assert_includes response.body, "Original private message"
    get conversation_path(@sender)
    assert_select "button", text: "Return to inbox"
    assert MessageReport.submit!(@reader, @message.id, "spam")

    sender_session = open_session
    sender_session.sign_in(@sender)
    sender_session.get conversations_path
    sender_session.assert_includes sender_session.response.body, "Original private message"
    sender_session.get conversations_path(archived: 1)
    sender_session.assert_select ".mailbox .row", count: 0
    stranger = open_session
    stranger.sign_in(@other)
    stranger.put conversation_archive_path(@sender)
    stranger.assert_response :not_found

    PrivateMessage.deliver!(@sender, @reader.id, body: @message.body, key: @message.submission_key)
    assert_equal @reader, ConversationArchive.sole.member
    assert_difference "PrivateMessage.count" do
      PrivateMessage.deliver!(@sender, @reader.id, body: "New message", key: SecureRandom.hex(16))
    end
    assert_empty ConversationArchive.all
    get conversations_path
    assert_includes response.body, "New message"
    assert_equal "Original private message", @message.reload.body
    assert_equal "Original private message", MessageReport.sole.body
  end

  test "ignore is voluntary, collapses only the ignored member's posts and show once leaves the setting" do
    topic = @forum.start_topic(@sender, "Discussion", "First ignored text")
    reply = topic.posts.create!(member: @sender, body: "Second ignored text")
    topic.posts.create!(member: @owner, body: "Staff announcement")
    topic.posts.create!(member: @other, body: "Ordinary reply")
    sign_in(@reader)
    get member_path(@sender)
    assert_select "button", text: "Ignore posts"
    put member_ignore_path(@sender)
    assert_equal @reader, MemberIgnore.sole.member
    get topic_path(topic)
    assert_select ".ignored-post", count: 2
    assert_not_includes response.body, "First ignored text"
    assert_not_includes response.body, "Second ignored text"
    assert_includes response.body, "Staff announcement"
    assert_includes response.body, "Ordinary reply"
    get topic_path(topic, show_post: reply.id)
    assert_includes response.body, "Second ignored text"
    assert_not_includes response.body, "First ignored text"
    assert MemberIgnore.exists?(member: @reader, ignored: @sender)

    topic.update!(pinned: true)
    get topic_path(topic)
    assert_includes response.body, "First ignored text"
    put member_ignore_path(@owner)
    assert_response :forbidden
    delete member_ignore_path(@sender)
    assert_empty MemberIgnore.all
    assert_empty MessageBlock.all
  end

  test "private data download includes the current reader's preferences and archived messages" do
    ConversationArchive.create!(member: @reader, peer: @sender)
    ConversationIgnore.create!(member: @reader, peer: @sender)
    MemberIgnore.create!(member: @reader, ignored: @sender)
    ForumWatch.create!(member: @reader, forum: @forum)
    MemberIgnore.create!(member: @other, ignored: @sender)
    download = PersonalArchive.new(@reader).build
    Zip::InputStream.open(download) do |zip|
      while (entry = zip.get_next_entry)
        next unless entry.name == "data.jsonl"

        rows = zip.read.lines.map { |line| JSON.parse(line) }
        assert_equal [@message.id], rows.select { |row| row["type"] == "message" }.map { |row| row["id"] }
        assert_equal [@sender.id], rows.select { |row| row["type"] == "conversation_archive" }.map { |row| row["peer_id"] }
        assert_equal [@sender.id], rows.select { |row| row["type"] == "conversation_ignore" }.map { |row| row["peer_id"] }
        assert_equal [@sender.id], rows.select { |row| row["type"] == "ignored_member" }.map { |row| row["ignored_id"] }
        assert_equal [@forum.id], rows.select { |row| row["type"] == "forum_watch" }.map { |row| row["forum_id"] }
        return
      end
    end
    flunk "data.jsonl missing"
  ensure
    download&.close
  end

  test "conversation ignore collapses previews and unread badges only for its owner and show once preserves reports" do
    owner_notice = PrivateMessage.deliver!(@owner, @reader.id, body: "Staff notice", key: SecureRandom.hex(16))
    sign_in(@reader)
    put conversation_ignore_path(@sender)
    assert_redirected_to conversation_path(@sender)
    get conversations_path
    assert_includes response.body, "Ignored conversation"
    assert_not_includes response.body, "Original private message"
    assert_includes response.body, "Staff notice"
    assert_select "#member-status", /1 unread message/

    get conversation_path(@sender)
    assert_not_includes response.body, "Original private message"
    assert_nil @message.reload.read_at
    get conversation_path(@sender, show_once: 1)
    assert_includes response.body, "Original private message"
    assert_select "a[href=?]", new_message_report_path(message_id: @message.id)
    assert_equal @reader, ConversationIgnore.sole.member
    assert @message.reload.read_at
    assert_nil owner_notice.reload.read_at
    put conversation_ignore_path(@owner)
    assert_response :forbidden
    delete conversation_ignore_path(@sender)
    assert_empty ConversationIgnore.all
  end
end
