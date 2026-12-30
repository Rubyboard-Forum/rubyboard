require "test_helper"

class InboxNavigationTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Willow")
    @sender = create_member(name: "Blue_Sky")
    @other = create_member(name: "BlueMoon")
    sign_in @reader
  end

  test "an unread private message alone signals the account menu and links back from the profile" do
    send_message(@sender, @reader, "Radio meeting")
    get member_path(@sender)
    assert_select "summary .alert-badge", "1"
    assert_select "#member-status", /1 unread message/
    assert_select ".profile-actions a[href=?]", conversation_path(@sender)
    get new_conversation_path(recipient_id: @sender.id)
    assert_select ".mailbox a[href=?]", conversation_path(@sender)
    get conversation_path(@sender)
    assert_select "summary .alert-badge", count: 0

    MessageBlock.create!(member: @reader, blocked: @sender)
    get member_path(@sender)
    assert_select ".profile-message", count: 0
    assert_select ".profile-actions a[href=?]", message_blocks_path
    get new_conversation_path(recipient_id: @sender.id)
    assert_select ".mailbox textarea", count: 0
  end

  test "a post shortcut addresses its author and respects the readers own block" do
    forum = Category.create!(name: "Club").forums.create!(name: "Events")
    topic = forum.start_topic(@sender, "Radio meeting", "Thursday")
    topic.posts.create!(member: @reader, body: "Sounds good")
    get topic_path(topic)
    assert_select ".post-pm", count: 1
    assert_select ".post-pm[href=?]", new_conversation_path(recipient_id: @sender.id)
    MessageBlock.create!(member: @reader, blocked: @sender)
    get topic_path(topic)
    assert_select ".post-pm", count: 0
    guest = open_session
    guest.get topic_path(topic)
    guest.assert_select ".post-pm", count: 0
  end

  test "first unread link targets the correct message on the second page" do
    20.times do |i|
      PrivateMessage.create!(sender: @sender, recipient: @reader, body: "Message #{i}",
        submission_key: SecureRandom.hex(16), read_at: Time.current, created_at: 2.days.ago)
    end
    last = send_message(@sender, @reader, "Now")
    get conversations_path
    assert_select ".alert-new[href=?]", conversation_path(@sender, anchor: "message-#{last.id}")
    get conversation_path(@sender)
    assert_select "article#message-#{last.id}"
    assert_select ".pages [aria-current=page]", "2"
  end

  test "filter by participant and unread status without searching bodies or exposing other conversations" do
    send_message(@sender, @reader, "Original")
    send_message(@reader, @sender, "My response")
    send_message(@other, @reader, "Other thread")
    send_message(@sender, @other, "Stranger secret")
    get conversations_path(name: "UE_", unread: 1)
    assert_response :success
    assert_select ".mailbox .row", count: 1
    assert_select ".mailbox .row", /My response/
    assert_select ".mailbox .row", /1 unread/
    assert_not_includes response.body, "Stranger secret"
    get conversation_path(@sender)
    get conversations_path(unread: 1)
    assert_select ".mailbox .row", count: 1
    assert_select ".mailbox .row", /Other thread/
    get conversations_path(name: "Other thread")
    assert_select ".mailbox .row", count: 0
    assert_select ".mailbox a", "Show all messages"
  end

  test "an unread-only page keeps its filters and is consistent with the read conversation" do
    21.times do |index|
      peer = create_member(name: "Friend#{index}")
      send_message(peer, @reader, "Hello #{index}")
    end
    get conversations_path(name: "Friend", unread: 1, page: 2)
    assert_select ".mailbox .row", count: 1
    assert_select ".page-jump input[name=name][value=Friend]"
    assert_select ".page-jump input[name=unread][value='1']"
    assert_select ".pages a[rel=prev][href=?]", conversations_path(name: "Friend", unread: 1, page: 1)
  end

  private

  def send_message(from, to, body)
    PrivateMessage.deliver!(from, to.id, body: body, key: SecureRandom.hex(16))
  end
end
