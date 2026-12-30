require "test_helper"

class MemberLifecycleTest < ActionDispatch::IntegrationTest
  setup do
    @registration_override = ENV.delete("RUBYBOARD_REGISTRATION")
    @password = "correct horse battery staple"
    @replacement = "replacement good password"
  end

  teardown do
    ENV["RUBYBOARD_REGISTRATION"] = @registration_override
  end

  test "email-less signups can immediately save a printable one-time password recovery sheet" do
    RegistrationSetting.configure!("automatic")
    get new_registration_path
    assert_select "input[name=save_recovery_codes][type=checkbox][checked]"
    post registration_path, params: { name: "Joiner", password: @password, password_confirmation: @password, save_recovery_codes: "1" }
    assert_response :success
    assert_select "button[data-print]", text: "Print or save as PDF"
    assert_select "input[name=saved][required]"
    assert_select "#recovery-codes li", count: PasswordRecoveryCodes::CODE_COUNT
    assert_includes response.headers["Cache-Control"], "no-store"
    member = Member.find_by!(name: "Joiner")
    codes = css_select("#recovery-codes code").map(&:text)
    assert_equal 8, codes.uniq.size
    codes.each { |code| refute_includes member.password_recovery_digests, code }
    assert_equal 8, member.password_recovery_digests.length
    assert_nil member.email
    browser = open_session
    browser.post session_path, params: { email: member.name, password: @password }
    browser.assert_redirected_to root_path
    post password_recovery_path, params: recovery_params(member, codes.first, password: "bad")
    assert_response :unprocessable_content
    assert_equal 8, member.reload.password_recovery_digests.length
    post password_recovery_path, params: recovery_params(member, codes.first.upcase)
    assert_redirected_to new_session_path
    assert member.reload.matches_password?(@replacement)
    assert_equal 7, member.password_recovery_digests.length
    assert_empty member.sessions
    browser.get sessions_path
    browser.assert_redirected_to new_session_path
    post password_recovery_path, params: recovery_params(member, codes.first)
    assert_response :unprocessable_content
    assert_select ".alert", /Check your member name and password recovery code/
  end

  test "pending email-less account can save codes before approval and use them once approved" do
    RegistrationSetting.configure!("approval")
    post registration_path, params: { name: "Waiting", password: @password, password_confirmation: @password, save_recovery_codes: "1" }
    assert_response :success
    code = css_select("#recovery-codes code").first.text
    member = Member.pending_registration.sole
    post password_recovery_path, params: recovery_params(member, code)
    assert_response :unprocessable_content
    assert_equal 8, member.reload.password_recovery_digests.length
    owner = create_member(name: "Owner", role: "owner")
    staff = open_session
    staff.sign_in(owner)
    staff.patch approve_registration_settings_path(member)
    assert member.reload.login_allowed?
    post password_recovery_path, params: recovery_params(member, code)
    assert_redirected_to new_session_path
    assert member.reload.matches_password?(@replacement)
  end

  test "generating codes requires current password and rotates previous codes" do
    member = create_member
    old_codes = member.issue_password_recovery_codes!
    sign_in(member)
    get password_recovery_codes_path
    assert_response :success
    assert_includes response.body, "8 unused password recovery codes"
    refute_includes response.body, old_codes.first
    patch profile_path, params: { member: { signature: "Update", password_recovery_digests: [] } }
    assert_response :see_other
    assert_equal 8, member.reload.password_recovery_digests.size
    post password_recovery_codes_path, params: { current_password: "bad" }
    assert_response :unprocessable_content
    assert_equal 8, member.reload.password_recovery_digests.size
    post password_recovery_codes_path, params: { current_password: @password }
    assert_response :success
    newer = css_select("#recovery-codes code").map(&:text)
    assert_empty newer & old_codes
    assert_equal 8, member.reload.password_recovery_digests.size
    delete session_path
    post password_recovery_path, params: recovery_params(member, old_codes.first)
    assert_response :unprocessable_content
    post password_recovery_path, params: recovery_params(member, newer.first)
    assert_redirected_to new_session_path
  end

  test "owner password recovery retains authenticator and one-time second factor requirements" do
    owner = create_member(name: "Owner", role: "owner")
    sign_in(owner)
    otp_key = owner.reload.otp_secret
    password_codes = owner.issue_password_recovery_codes!
    delete session_path
    post password_recovery_path, params: recovery_params(owner, password_codes.first)
    assert_redirected_to new_session_path
    assert_equal otp_key, owner.reload.otp_secret
    assert_equal 8, owner.otp_recovery_digests.size
    post session_path, params: { email: owner.name, password: @replacement }
    assert_redirected_to new_two_factor_path
    assert_empty owner.sessions
    post two_factor_path, params: { otp_code: password_codes.second }
    assert_response :unprocessable_content
    assert_empty owner.sessions
    travel 31.seconds do
      post two_factor_path, params: { otp_code: ROTP::TOTP.new(otp_key).now }
      assert_redirected_to root_path
    end
  end

  test "a closure requires explicit confirmation and active correct password and refuses current owners" do
    member = create_member(name: "Reader")
    get account_closure_path
    assert_redirected_to new_session_path
    sign_in(member)
    get account_closure_path
    assert_response :success
    assert_select "a[href=?]", personal_export_path
    { acknowledge: "0", confirm_name: "reader", current_password: "bad" }.each do |field, bad|
      delete account_closure_path, params: closure_params(member).merge(field => bad)
      assert_response :unprocessable_content
      assert member.reload.login_allowed?
    end
    assert member.sessions.exists?
    delete session_path
    owner = create_member(name: "Keeper", role: "owner")
    sign_in(owner)
    get account_closure_path
    assert_select "form[action=?]", account_closure_path, count: 0
    delete account_closure_path, params: closure_params(owner)
    assert_response :unprocessable_content
    assert owner.reload.login_allowed?
  end

  test "a former owner can close and the long-standing thread, messages and evidence retain attribution" do
    member = create_member(name: "LongTime", role: "owner", signature: "My old signature", show_online: true)
    peer = create_member(name: "Peer")
    owner = create_member(name: "Keeper", role: "owner")
    group = Group.create!(name: "Staff group")
    group.memberships.create!(member: member)
    forum = Category.create!(name: "Archive").forums.create!(name: "History")
    topic = forum.start_topic(member, "Long-running discussion", "The first post")
    12.times { |i| topic.posts.create!(member: (i.even? ? member : peer), body: "Entry #{i}") }
    quote = topic.posts.create!(member: peer, body: "> LongTime wrote:\n> The first post\nReply")
    poll = Poll.create!(topic: topic, member: member, question: "Choice?", options: %w[One Two])
    PollVote.create!(poll: poll, member: member, choice: 1)
    photo = PostImage.create!(post: topic.posts.first, member: member, alt_text: "Old photo", jpeg: "bytes")
    sign_in(member)
    assert member.reload.two_factor_enabled?
    password_code = member.issue_password_recovery_codes!.first
    # A previous staff action and ongoing assignment must remain coherent.
    event = ModerationEvent.record!(actor: member, action: :edit_post, target: quote, forum: forum, reason: "Corrected a date")
    report = Report.create!(post_id: quote.id, author: peer, reporter: owner, forum: forum, category: "spam", assignee: member)
    report.create_evidence!(body: quote.body, title: topic.title, revision: 0, expires_at: 1.day.from_now)
    # Relinquish role before closure. The old authenticator still exists in this
    # fixture to prove subsequent closure clears all its secrets too.
    member.update!(role: "member")
    sign_in(member)
    other = open_session
    other.sign_in(member)
    member.issue_recovery_token!
    message = PrivateMessage.deliver!(member, peer.id, body: "Keep the recipient's copy", key: SecureRandom.hex(16))
    reverse = PrivateMessage.deliver!(peer, member.id, body: "Same conversation", key: SecureRandom.hex(16))
    Avatar.create!(member: member, jpeg_data: "avatar bytes")
    member.update!(avatar_version: SecureRandom.hex(12))
    TopicFollow.create!(member: member, topic: topic, kind: "subscription")
    ForumWatch.create!(member: member, forum: forum)
    ForumMute.create!(member: member, forum: forum)
    ReadMark.advance(member, topic.id => quote.id)
    SavedSearch.store!(member, "Saved", PostSearch.new(member, q: "Entry"))
    AlertMail.new(member: member).reset_delivery("daily")
    Alert.find_or_create_by!(member: member, post: quote) { |alert| alert.reason = "reply" }
    MessageBlock.create!(member: member, blocked: peer)
    MemberIgnore.create!(member: member, ignored: peer)
    ConversationArchive.create!(member: member, peer: peer)
    ConversationIgnore.create!(member: member, peer: peer)
    composition = Composition.new(member, topic, { body: "Private draft", submission_key: SecureRandom.uuid })
    composition.save!
    held = PostReview.hold!(member, forum, Composition.new(member, topic, { body: "Held submission", submission_key: SecureRandom.uuid }))
    assert_difference "Member.count", 0 do
      assert_no_difference %w[Post.count PollVote.count PostImage.count PrivateMessage.count Report.count ModerationEvent.count] do
        delete account_closure_path, params: closure_params(member)
        assert_redirected_to root_path
      end
    end
    member.reload
    assert member.closed?
    assert_not member.login_allowed?
    assert_not member.accepts_private_messages?
    %i[email verified_at password_digest email_less_status otp_secret reset_nonce pending_challenge_digest signature avatar_version].each do |field|
      assert_nil member.public_send(field), field
    end
    assert_empty member.otp_recovery_digests
    assert_empty member.password_recovery_digests
    assert_empty member.sessions
    assert_empty member.memberships
    assert_not member.show_online?
    [Avatar, Draft, SavedSearch, TopicFollow, ForumWatch, ForumMute, ReadMark, Alert, AlertMail, MessageBlock, MemberIgnore, ConversationArchive, ConversationIgnore].each do |model|
      assert_empty model.where(member: member), model.name
    end
    assert_equal "withdrawn", held.reload.decision
    assert_nil held.payload
    assert_nil report.reload.assignee_id
    assert_equal member, event.reload.actor
    assert_equal member, photo.reload.member
    assert_equal({ 1 => 1 }, poll.reload.results)
    assert_not Member.directory.exists?(member.id)
    assert Member.attributed.exists?(member.id)
    assert_raises(ActiveRecord::RecordInvalid) { member.update!(closed_at: nil) }
    member.reload
    assert_raises(ActiveRecord::RecordInvalid) { create_member(name: member.name, email: "different@example.test") }
    assert create_member(name: "NewMember", email: "longtime@example.test").login_allowed?
    other.get sessions_path
    other.assert_redirected_to new_session_path
    post session_path, params: { email: member.name, password: @password }
    assert_response :unprocessable_content
    post password_recovery_path, params: recovery_params(member, password_code)
    assert_response :unprocessable_content
    assert_raises(PersonalArchive::SignedOut) { PersonalArchive.new(member).build }
    get topic_path(topic, page: 2)
    assert_response :success
    assert_includes response.body, "LongTime wrote"
    get member_path(member)
    assert_response :success
    assert_includes response.body, "Closed account"
    refute_includes response.body, "My old signature"
    get search_path(author: member.name)
    assert_response :success
    assert_includes response.body, "The first post"
    sign_in(peer)
    get conversation_path(member)
    assert_response :success
    assert_select "p.private-body", text: message.body
    assert_select "p.private-body", text: reverse.body
    assert_select "textarea[name=body]", count: 0
    assert_raises(PostingPolicy::Blocked) { PrivateMessage.deliver!(peer, member.id, body: "New", key: SecureRandom.hex(16)) }
  end

  private

  def recovery_params(member, code, password: @replacement)
    { member_name: member.name, password_recovery_code: code, password: password, password_confirmation: password }
  end

  def closure_params(member)
    { acknowledge: "1", confirm_name: member.name, current_password: @password }
  end
end
