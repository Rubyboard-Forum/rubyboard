require "test_helper"

class PrivateMessagePreferenceTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Maple")
    @sender = create_member(name: "Willow")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = @forum.start_topic(@reader, "Quiet club", "Welcome to the board")
    @past = PrivateMessage.deliver!(@sender, @reader.id, body: "Earlier message remains", key: SecureRandom.hex(16))
  end

  test "members can change only their own incoming message preference independently of alert email" do
    assert @reader.receive_private_messages?
    assert @reader.accepts_private_messages?
    AlertMail.configure(@reader, "daily")
    settings = AlertMail.find_by!(member: @reader).attributes
    sign_in(@reader)

    get edit_profile_path
    assert_response :success
    assert_select "label[for=member_receive_private_messages]", text: "Accept private messages"
    assert_select "input[type=checkbox][name='member[receive_private_messages]'][checked]"
    patch profile_path, params: { id: @sender.id, member: { id: @sender.id, receive_private_messages: "0", locale: "es-ES" } }
    assert_redirected_to member_path(@reader)
    assert_not @reader.reload.receive_private_messages?
    assert_not @reader.accepts_private_messages?
    assert @sender.reload.receive_private_messages?
    assert @reader.login_allowed?
    assert_equal settings, AlertMail.find_by!(member: @reader).attributes

    get edit_profile_path
    assert_response :success
    assert_select "label[for=member_receive_private_messages]", text: "Aceptar mensajes privados"
    assert_select "input[type=checkbox][name='member[receive_private_messages]'][checked]", count: 0
    patch profile_path, params: { member: { signature: "Unrelated update" } }
    assert_redirected_to member_path(@reader)
    assert_not @reader.reload.receive_private_messages?

    get conversations_path
    assert_response :success
    assert_includes response.body, @past.body
    get conversation_path(@sender)
    assert_response :success
    assert_includes response.body, @past.body
    assert_includes response.body, "No estás aceptando mensajes privados"
    assert @past.reload.read_at
    assert_select "a[href=?]", new_message_report_path(message_id: @past.id)
    assert_select "form[action=?]", reply_conversation_path(@sender)
    assert_difference "PrivateMessage.count", 1 do
      post reply_conversation_path(@sender), params: { body: "Outgoing from the opted-out reader", submission_key: SecureRandom.hex(16) }
      assert_response :see_other
    end
    assert_equal @sender, PrivateMessage.last.recipient
    assert_equal settings, AlertMail.find_by!(member: @reader).attributes
    patch profile_path, params: { member: { receive_private_messages: "1" } }
    assert_redirected_to member_path(@reader)
    assert @reader.reload.accepts_private_messages?
  end

  test "opting out removes PM shortcuts and blocks new delivery and direct replies even from open forms" do
    sign_in(@sender)
    get member_path(@reader)
    assert_select ".profile-message[href=?]", new_conversation_path(recipient_id: @reader.id)
    get topic_path(@topic)
    assert_select ".post-pm[href=?]", new_conversation_path(recipient_id: @reader.id)
    get new_conversation_path(recipient_id: @reader.id)
    assert_response :success
    key = css_select("input[name=submission_key]").first["value"]
    @reader.update!(receive_private_messages: false)
    get member_path(@reader)
    assert_select ".profile-message", count: 0
    assert_select ".profile-actions a[href=?]", conversation_path(@reader)
    get topic_path(@topic)
    assert_select ".post-pm[href=?]", new_conversation_path(recipient_id: @reader.id), count: 0
    get new_conversation_path(recipient_id: @reader.id)
    assert_response :not_found
    get conversation_path(@reader)
    assert_response :success
    assert_includes response.body, @past.body
    assert_includes response.body, "This member is not accepting private messages."
    assert_select "form[action=?]", reply_conversation_path(@reader), count: 0
    assert_no_difference "PrivateMessage.count" do
      post conversations_path, params: { recipient_id: @reader.id, body: "Stale compose form", submission_key: key }
      assert_response :unprocessable_content
      assert_includes response.body, "You cannot send a message to this member."
      assert_select "textarea", text: "Stale compose form"
      post conversations_path, params: { to: @reader.name.downcase, body: "Name-based compose", submission_key: SecureRandom.hex(16) }
      assert_response :unprocessable_content
      post reply_conversation_path(@reader), params: { body: "Stale direct reply", submission_key: SecureRandom.hex(16) }
      assert_response :unprocessable_content
      assert_select "textarea", text: "Stale direct reply"
      assert_raises(PostingPolicy::Blocked) do
        PrivateMessage.deliver!(@sender, @reader.id, body: "Model delivery", key: SecureRandom.hex(16))
      end
    end
    assert_equal "Earlier message remains", @past.reload.body

    # Re-enabling acceptance makes the shortcuts and reply available, but
    # independent bilateral member blocks still apply.
    @reader.update!(receive_private_messages: true)
    get member_path(@reader)
    assert_select ".profile-message"
    get conversation_path(@reader)
    assert_select "form[action=?]", reply_conversation_path(@reader)
    assert_difference "PrivateMessage.count", 1 do
      post reply_conversation_path(@reader), params: { body: "Reply after re-enabling", submission_key: SecureRandom.hex(16) }
      assert_response :see_other
    end
    MessageBlock.create!(member: @reader, blocked: @sender)
    assert_no_difference "PrivateMessage.count" do
      post reply_conversation_path(@reader), params: { body: "Blocked despite acceptance", submission_key: SecureRandom.hex(16) }
      assert_response :unprocessable_content
    end
  end

  test "an opted-out sender's imported letter remains readable without a reply shortcut" do
    letter = ImportedMessage.create!(sender: @reader, sent_copy: true, subject: "Imported letter",
      body: "Retained imported body", created_at: 4.years.ago, expires_at: 48.hours.from_now)
    copy = letter.recipients.create!(member: @sender, kept: true, blind: false, opened: false)
    sign_in(@sender)
    get imported_message_path(letter)
    assert_select "a[href=?]", new_conversation_path(recipient_id: @reader.id)
    @reader.update!(receive_private_messages: false)
    get imported_message_path(letter)
    assert_response :success
    assert_includes response.body, letter.body
    assert_select "a[href=?]", new_conversation_path(recipient_id: @reader.id), count: 0
    assert copy.reload.opened?
    assert_equal "Retained imported body", letter.reload.body
  end
end
