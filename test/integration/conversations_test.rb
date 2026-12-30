require "test_helper"

class ConversationsTest < ActionDispatch::IntegrationTest
  setup do
    @sender = create_member(name: "West")
    @recipient = create_member(name: "Bay")
    @outsider = create_member(name: "Harbour")
    @owner = create_member(name: "Review", role: "owner")
  end

  test "profile shortcut targets an active account and excludes self, guests and unavailable authors" do
    get member_path(@recipient)
    assert_select ".profile-message", count: 0
    sign_in(@sender)
    [@recipient, Member.create!(name: "Poppy", email_less_status: "active", password: "example trail lantern")].each do |peer|
      get member_path(peer)
      assert_select ".profile-message[href=?]", new_conversation_path(recipient_id: peer.id), text: "Send message"
      assert_select ".profile-message .menu-icon.mail"
      get new_conversation_path(recipient_id: peer.id)
      assert_select "input[name=recipient_id][value=?]", peer.id.to_s
      assert_select "input[value='Send message']"
    end
    @recipient.update!(suspended_at: Time.current)
    [@sender, @recipient, Member.create!(name: "DemoAuthor")].each do |peer|
      get member_path(peer)
      assert_select ".profile-message", count: 0
      get new_conversation_path(recipient_id: peer.id)
      assert_response :not_found
      assert_no_difference "PrivateMessage.count" do
        post conversations_path, params: { recipient_id: peer.id, body: "Blocked", submission_key: SecureRandom.hex(16) }
        assert_response :unprocessable_content
      end
    end
  end

  test "send, retry, reply and show only one thread per pair" do
    sign_in(@sender)
    get new_conversation_path
    assert_response :success
    assert_select "input[name=to]"
    assert_includes response.body, "180 days"
    key = css_select("input[name=submission_key]").first["value"]
    assert_difference "PrivateMessage.count", 1 do
      2.times do
        post conversations_path, params: { to: " bay ", body: "A private <tag>", submission_key: key, sender_id: @outsider.id }
        assert_response :see_other
      end
      post conversations_path, params: { to: "Harbour", body: "Moved?", submission_key: key }
      assert_response :unprocessable_content
    end
    message = PrivateMessage.sole
    assert_equal @sender, message.sender
    assert_equal @recipient, message.recipient
    refute_includes message.body_before_type_cast, "A private"
    get conversation_path(@recipient)
    assert_response :success
    assert_nil message.reload.read_at
    assert_includes response.body, "A private &lt;tag&gt;"
    assert_select "a", text: "Report", count: 0
    delete session_path
    sign_in(@recipient)
    get conversations_path
    assert_response :success
    assert_select ".alert-new", text: "1 unread"
    assert_nil message.reload.read_at
    head conversation_path(@sender)
    assert_response :success
    assert_nil message.reload.read_at
    get conversation_path(@sender)
    assert_response :success
    assert message.reload.read_at
    assert_select "a", text: "Report", count: 1
    post reply_conversation_path(@sender), params: { submission_key: SecureRandom.hex(16), body: "Back again", to: "Review" }
    assert_response :see_other
    assert_equal @sender, PrivateMessage.last.recipient
    get conversations_path
    assert_select ".mailbox .row", count: 1
    assert_includes response.body, "Back again"
    assert_not_includes response.body, "A private"
    assert_empty ActionMailer::Base.deliveries
  end

  test "profile messages and blocks address the account even after a handle is reused" do
    sign_in(@sender)
    get new_conversation_path(recipient_id: @recipient.id)
    assert_response :success
    assert_select "input[name=recipient_id][value=?]", @recipient.id.to_s
    assert_select "input[name=to]", count: 0
    @recipient.update!(name: "Renamed")
    @outsider.update!(name: "Bay")
    post conversations_path, params: { recipient_id: @recipient.id, submission_key: SecureRandom.hex(16),
      to: "Bay", body: "Same person" }
    assert_equal @recipient, PrivateMessage.sole.recipient
    post message_blocks_path, params: { blocked_id: @recipient.id, blocked_name: "Bay" }
    assert_equal @recipient, MessageBlock.sole.blocked
  end

  test "guests, strangers and staff cannot read, reply, or report a guessed message" do
    message = deliver("HiddenCode987")
    get conversations_path
    assert_redirected_to new_session_path
    post reply_conversation_path(@sender)
    assert_redirected_to new_session_path
    [@outsider, @owner].each do |actor|
      sign_in(actor)
      [conversation_path(@sender), conversation_path(@recipient), new_message_report_path(message_id: message.id)].each do |url|
        get url
        assert_response :not_found
        assert_not_includes response.body, "HiddenCode987"
      end
      get conversation_path(@sender, format: :json)
      assert_response :not_found
      assert_no_difference ["MessageReport.count", "PrivateMessage.count"] do
        post message_reports_path, params: { message_id: message.id, category: "spam" }
        assert_response :not_found
        post reply_conversation_path(@sender), params: { submission_key: SecureRandom.hex(16), body: "Hello" }
        assert_response :not_found
      end
      [conversations_path, member_path(@sender)].each do |url|
        get url
        assert_response :success
        assert_not_includes response.body, "HiddenCode987"
      end
      get search_path(q: "HiddenCode987")
      assert_response :success
      assert_includes response.body, "0 posts"
      delete session_path
    end
    assert_nil message.reload.read_at
  end

  test "only the recipient can report and only an uninvolved owner can review the selected message" do
    message = deliver("Only this one")
    deliver("Keep the rest private")
    sign_in(@sender)
    post message_reports_path, params: { message_id: message.id, category: "spam" }
    assert_response :not_found
    delete session_path
    sign_in(@recipient)
    get new_message_report_path(message_id: message.id)
    assert_response :success
    assert_includes response.body, "90 days"
    assert_not_includes response.body, "Keep the rest private"
    form = assert_select("form[action=?]", message_reports_path, count: 1).first
    fields = form.css("input[type=hidden]").to_h { |input| [input["name"], input["value"]] }
    post form["action"], params: fields.merge(category: "unknown")
    assert_response :unprocessable_content
    assert_select "input[name=message_id][value=?]", message.id.to_s
    assert_difference "MessageReport.count", 1 do
      2.times do
        post form["action"], params: fields.merge(category: "harassment",
          body: "fake", author_id: @outsider.id, reviewer_id: @owner.id)
      end
    end
    report = MessageReport.sole
    assert_equal @sender, report.author
    assert_equal "Only this one", report.body
    refute_includes report.body_before_type_cast, "Only this one"
    get message_report_path(report)
    assert_response :forbidden
    delete session_path
    @sender.update!(role: "owner")
    sign_in(@sender)
    get message_report_path(report)
    assert_response :not_found
    patch message_report_path(report), params: { outcome: "dismissed" }
    assert_response :not_found
    delete session_path
    sign_in(@owner)
    get message_reports_path
    assert_response :success
    assert_select "a[href=?]", message_report_path(report)
    get message_report_path(report)
    assert_response :success
    assert_includes response.body, "Only this one"
    assert_not_includes response.body, "Keep the rest private"
    patch message_report_path(report), params: { outcome: "handled", reviewer_id: @outsider.id }
    assert_redirected_to message_reports_path
    assert_equal @owner, report.reload.reviewer
    assert_equal "handled", report.outcome
    patch message_report_path(report), params: { outcome: "dismissed" }
    assert_response :unprocessable_content
    assert_equal "handled", report.reload.outcome
    get message_reports_path(queue: "closed")
    assert_select "a[href=?]", message_report_path(report)
  end

  test "blocking is mutual for delivery, scoped for removal and preserves report access" do
    message = deliver("Keep this")
    sign_in(@recipient)
    post message_blocks_path, params: { blocked_name: "west", member_id: @outsider.id }
    assert_redirected_to message_blocks_path
    follow_redirect!
    assert_response :success
    assert_equal @recipient, MessageBlock.sole.member
    [@recipient, @sender].each do |actor|
      peer = actor == @sender ? @recipient : @sender
      assert_raises(PostingPolicy::Blocked) { PrivateMessage.deliver!(actor, peer.id, body: "New", key: SecureRandom.hex(16)) }
    end
    get conversation_path(@sender)
    assert_includes response.body, "Keep this"
    assert_select "textarea[name=body]", count: 0
    get new_message_report_path(message_id: message.id)
    assert_response :success
    delete session_path
    sign_in(@sender)
    delete message_block_path(@sender)
    assert_equal 1, MessageBlock.count
    post reply_conversation_path(@recipient), params: { submission_key: SecureRandom.hex(16), body: "Not sent" }
    assert_response :unprocessable_content
    assert_select "textarea", text: "Not sent"
    delete session_path
    sign_in(@recipient)
    delete message_block_path(@sender)
    assert_empty MessageBlock.all
    assert_difference "PrivateMessage.count", 1 do
      deliver("OK again")
    end
  end

  test "recipient name only, active accounts, board controls and body limits" do
    sign_in(@sender)
    pending = create_member(name: "Pending", verified_at: nil)
    @outsider.update!(suspended_at: Time.current)
    assert_no_difference "PrivateMessage.count" do
      [@recipient.email, @sender.name, @outsider.name, pending.name, "Missing"].each do |to|
        post conversations_path, params: { to: to, submission_key: SecureRandom.hex(16), body: "Hello" }
        assert_response :unprocessable_content
      end
      [" ", "x" * 4_001].each do |body|
        assert_raises(ActiveRecord::RecordInvalid) { deliver(body) }
      end
      settings = BoardSetting.create!(id: 1, read_only: true)
      assert_raises(PostingPolicy::Blocked) { deliver("No") }
      settings.update!(read_only: false, links_per_post: 0)
      assert_raises(PostingPolicy::Blocked) { deliver("https://example.test") }
      settings.update!(review_first_post: true)
      assert_raises(PostingPolicy::Blocked) { deliver("No") }
      settings.update!(review_first_post: false)
      Member.find(@sender.id).update!(suspended_at: Time.current)
      assert_raises(ForumWrite::Forbidden) { deliver("No") }
      get conversations_path
      assert_redirected_to new_session_path
    end
  end

  test "established accounts have persistent flood and distinct recipient limits" do
    @sender.update!(created_at: 30.days.ago)
    5.times { deliver("Hello") }
    assert_raises(PostingPolicy::Blocked) { deliver("Six") }
    travel 2.minutes
    9.times do |index|
      travel 2.minutes
      member = create_member(name: "Peer#{index}")
      PrivateMessage.deliver!(@sender, member.id, body: "Hi", key: SecureRandom.hex(16))
    end
    assert_raises(PostingPolicy::Blocked) do
      PrivateMessage.deliver!(@sender, @outsider.id, body: "Hi", key: SecureRandom.hex(16))
    end
    travel 25.hours
    assert_difference "PrivateMessage.count", 1 do
      deliver("Another day")
    end
  end

  test "only messages on the rendered page are marked and new replies are not swallowed" do
    21.times do |index|
      travel 2.minutes if (index % 5).zero?
      deliver("Message #{index}")
    end
    sign_in(@recipient)
    get conversation_path(@sender)
    assert_response :success
    assert_select ".mailbox article", count: 20
    assert_equal 1, PrivateMessage.unread_for(@recipient).count
    get conversation_path(@sender)
    assert_select ".mailbox article", count: 1
    assert_includes response.body, "Message 20"
    assert_equal 0, PrivateMessage.unread_for(@recipient).count
  end

  test "messages and reported copies have independent expiry before daily cleanup" do
    message = deliver("Expiry check")
    MessageReport.submit!(@recipient, message.id, "spam")
    travel 91.days
    assert_empty MessageReport.reviewable_by(@owner)
    assert_equal 1, PrivateMessage.unread_for(@recipient).count
    PrivateMessage.purge_expired!
    assert_empty MessageReport.all
    later = deliver("Recent message")
    travel 179.days
    fresh = MessageReport.submit!(@recipient, later.id, "spam")
    travel 2.days
    PrivateMessage.purge_expired!
    assert_empty PrivateMessage.all
    assert_equal fresh, MessageReport.reviewable_by(@owner).sole
    travel 89.days
    assert_empty PrivateMessage.latest_for(@recipient)
    assert_empty PrivateMessage.unread_for(@recipient)
    assert_empty MessageReport.reviewable_by(@owner)
    PrivateMessage.purge_expired!
    assert_empty PrivateMessage.all
    assert_empty MessageReport.all
  end

  private

  def deliver(body)
    PrivateMessage.deliver!(@sender, @recipient.id, body: body, key: SecureRandom.hex(16))
  end
end
