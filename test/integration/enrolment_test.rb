require "test_helper"

class EnrolmentTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @mode = ENV["RUBYBOARD_REGISTRATION"]
    ENV["RUBYBOARD_REGISTRATION"] = "open"
    @email = "river@example.test"
    @password = "a longer password"
    @credentials = { password: @password, password_confirmation: @password }
  end

  teardown do
    ENV["RUBYBOARD_REGISTRATION"] = @mode
  end

  test "registration starts with email ownership and ignores a forged email or role" do
    get new_registration_path
    assert_select "input[name=email]"
    assert_no_difference "Member.count" do
      assert_emails 1 do
        post verification_path, params: { email: "  RIVER@example.test  " }
      end
      assert_redirected_to new_verification_path
      follow_redirect!
      assert_select "h1", "Check your email"
    end
    assert_equal [@email], ActionMailer::Base.deliveries.last.to
    token = delivered_token
    get new_registration_path(token: token)
    assert_select "input[name=name]"
    assert_select "input[name=token][value=?]", token
    data = @credentials.merge(token: token, name: "River", email: "forged@example.test", role: "owner")
    assert_difference "Member.count" do
      post registration_path, params: data
    end
    assert_redirected_to new_session_path
    member = Member.find_by!(email: @email)
    assert member.verified?
    assert member.authenticate(@password)
    assert_not member.staff?
    assert_no_difference "Member.count" do
      post registration_path, params: data.merge(name: "Other")
      assert_redirected_to new_registration_path
    end
  end

  test "resend retires old links and a mail scanner visiting the fresh link does not consume it" do
    post verification_path, params: { email: @email }
    stale = delivered_token
    travel 61.seconds
    post verification_path, params: { email: @email }
    fresh = delivered_token
    get new_registration_path(token: stale)
    assert_redirected_to new_registration_path
    2.times do
      get new_registration_path(token: fresh)
      assert_response :success
    end
    travel 61.minutes do
      post registration_path, params: @credentials.merge(token: fresh, name: "River")
      assert_redirected_to new_registration_path
    end
  end

  test "sign-up rejects an existing name, blank password and missing confirmation without burning the link" do
    create_member(name: "River", email: "used@example.test")
    post verification_path, params: { email: @email }
    token = delivered_token
    assert_no_difference "Member.count" do
      post registration_path, params: @credentials.merge(token: token, name: "rIVer")
      assert_response 422
      post registration_path, params: { token: token, name: "Logan", password: @password }
      assert_response 422
      post registration_path, params: { token: token, name: "Logan" }
      assert_response 422
    end
    post registration_path, params: @credentials.merge(token: token, name: "Logan")
    assert_redirected_to new_session_path
  end

  test "a registered address and an unknown address get the same sign-up response" do
    create_member(name: "River", email: @email)
    assert_no_emails do
      post verification_path, params: { email: @email.upcase }
      assert_redirected_to new_verification_path
    end
    post verification_path, params: { email: "fresh@example.test" }
    assert_redirected_to new_verification_path
  end

  test "closed registration rejects outstanding invitations and new requests" do
    owner = create_member(role: "owner")
    _, token = Invitation.issue!(@email, inviter: owner)
    ENV["RUBYBOARD_REGISTRATION"] = "closed"
    assert_no_emails do
      post verification_path, params: { email: @email }
      assert_redirected_to new_registration_path
    end
    assert_no_difference "Member.count" do
      post registration_path, params: @credentials.merge(name: "River", token: token)
      assert_redirected_to new_registration_path
    end
  end

  test "invite-only registration accepts only staff invitations and only once" do
    owner = create_member(role: "owner")
    _, public_link = Invitation.issue!(@email)
    ENV["RUBYBOARD_REGISTRATION"] = "invite"
    assert_no_emails { post verification_path, params: { email: @email } }
    post registration_path, params: @credentials.merge(name: "River", token: public_link)
    assert_redirected_to new_registration_path
    _, invitation = Invitation.issue!(@email, inviter: owner)
    2.times do
      get new_registration_path(token: invitation)
      assert_response :success
    end
    travel 8.days do
      get new_registration_path(token: invitation)
      assert_redirected_to new_registration_path
    end
    post registration_path, params: @credentials.merge(name: "River", token: invitation)
    assert_redirected_to new_session_path
    assert_nil Invitation.for_token(invitation)
  end

  test "ordinary members cannot issue invitations" do
    sign_in(create_member)
    assert_no_difference "Invitation.count" do
      post invitations_path, params: { email: @email }
    end
  end

  test "an owner can send, replace and revoke an invitation" do
    sign_in(create_member(role: "owner"))
    get invitations_path
    assert_response :success
    assert_emails 1 do
      post invitations_path, params: { email: @email }
      assert_redirected_to invitations_path
    end
    first = delivered_token
    travel 61.seconds
    post invitations_path, params: { email: @email }
    second = delivered_token
    assert_nil Invitation.for_token(first)
    invitation = Invitation.for_token(second)
    assert_equal @email, invitation.email
    delete invitation_path(invitation)
    assert_nil Invitation.for_token(second)
  end

  test "suspension invalidates issued reset links and blocks pending invitations" do
    owner = create_member(role: "owner")
    _, invitation = Invitation.issue!(@email, inviter: owner)
    recovery = owner.issue_recovery_token!
    owner.update!(suspended_at: Time.current)
    assert_nil Member.recovery_for(recovery)
    assert_nil Invitation.for_token(invitation)
    owner.update!(suspended_at: nil)
    assert_nil Member.recovery_for(recovery)
  end

  test "signup and password emails share a rate limit by normalised address" do
    3.times { post verification_path, params: { email: @email } }
    post password_path, params: { email: "  #{@email.upcase} " }
    assert_response :too_many_requests
  end

  test "a missing or suspended account receives no reset link and the response stays generic" do
    member = create_member(email: @email)
    member.update!(suspended_at: Time.current)
    assert_no_emails do
      [@email, "unknown@example.test"].each do |address|
        post password_path, params: { email: address }
        assert_redirected_to new_password_path
        assert_equal "If this email belongs to an active account, check your inbox for a password reset link.", flash[:notice]
      end
    end
  end

  test "newer reset requests invalidate old links and the most recent expires" do
    create_member(email: @email)
    post password_path, params: { email: @email.upcase }
    stale = delivered_token
    travel 61.seconds
    post password_path, params: { email: @email }
    token = delivered_token
    get edit_password_path(token: stale)
    assert_redirected_to new_password_path
    travel 31.minutes do
      patch password_path, params: @credentials.merge(token: token)
      assert_redirected_to new_password_path
    end
  end

  test "password reset is single-use, confirms the new password and signs out other devices" do
    member = create_member(email: @email)
    other_browser = open_session
    other_browser.sign_in(member)
    post password_path, params: { email: @email }
    token = delivered_token
    get edit_password_path(token: token)
    assert_response :success
    patch password_path, params: { token: token, password: @password }
    assert_response 422
    patch password_path, params: { token: token }
    assert_response 422
    patch password_path, params: @credentials.merge(token: token)
    assert_redirected_to new_session_path
    assert member.reload.authenticate(@password)
    assert_nil member.reset_nonce
    patch password_path, params: @credentials.merge(token: token)
    assert_redirected_to new_password_path
    other_browser.get sessions_path
    other_browser.assert_redirected_to new_session_path
  end

  test "verification and reset links cannot be exchanged" do
    member = create_member
    recovery_token = member.issue_recovery_token!
    _, signup_token = Invitation.issue!(@email)
    get edit_password_path(token: signup_token)
    assert_redirected_to new_password_path
    get new_registration_path(token: recovery_token)
    assert_redirected_to new_registration_path
  end

  test "a delivery outage does not disclose account membership and signup can be retried" do
    create_member(email: @email)
    failing = Class.new do
      def deliver_now
        raise IOError, "local mail offline"
      end
    end
    assert_not AccountMailer.deliver(failing.new)
    previous = ActionMailer::Base.delivery_method
    begin
      ActionMailer::Base.delivery_method = :unavailable
      post password_path, params: { email: @email }
      assert_redirected_to new_password_path
      post verification_path, params: { email: "fresh@example.test" }
      assert_redirected_to new_verification_path
    ensure
      ActionMailer::Base.delivery_method = previous
    end
    travel 61.seconds
    assert_emails 1 do
      post verification_path, params: { email: "fresh@example.test" }
    end
  end

  private

  def delivered_token
    url = ActionMailer::Base.deliveries.last.body.decoded.lines.map(&:strip).find { |line| line.start_with?("http") }
    assert url, "Expected an email with a complete link"
    Rack::Utils.parse_query(URI(url).query).fetch("token")
  end
end
