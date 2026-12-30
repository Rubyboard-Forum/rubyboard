require "test_helper"

class EmailLessRegistrationTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @override = ENV.delete("RUBYBOARD_REGISTRATION")
    @password = "a weekend at the beach"
    @credentials = { name: "Reed", password: @password, password_confirmation: @password }
  end

  teardown do
    ENV["RUBYBOARD_REGISTRATION"] = @override
  end

  test "automatic sign-up stores no email, accepts a mixed case name and cannot use email recovery" do
    RegistrationSetting.configure!("automatic")
    get new_registration_path
    assert_select "input[name=email], input[name=token]", 0
    assert_select "input[name=name]", 1
    assert_select "input[type=submit][value='Create account']"
    assert_no_emails do
      post registration_path, params: @credentials.merge(email: "ignored@example.test", role: "owner", verified_at: Time.current)
      assert_redirected_to new_session_path
      account = Member.find_by!(name: "Reed")
      assert_nil account.email
      assert_not account.verified?
      assert account.login_allowed?
      assert_not account.staff?
      assert_nil account.issue_recovery_token!
      assert_not Member.recoverable.exists?(id: account.id)
      post password_path, params: { email: "" }
      post password_path, params: { email: "Reed" }
      post verification_path, params: { email: "other@example.test" }
      assert_empty Invitation.all
      post session_path, params: { email: "  rEEd ", password: @password }
      assert_redirected_to root_path
      assert_equal account, Session.sole.member
      account.update!(suspended_at: Time.current)
      assert_empty Session.all
      post session_path, params: { email: "Reed", password: @password }
      assert_response 422
    end
  end

  test "both modes validate passwords, confirmation and unique handles even without email" do
    Member.create!(name: "Sample")
    %w[automatic approval].each do |mode|
      RegistrationSetting.configure!(mode)
      assert_no_difference "Member.count" do
        [{ password: nil }, { password: "short", password_confirmation: "short" },
         { password_confirmation: nil }, { name: "sAMple" }, { name: "bad name" }].each do |bad|
          post registration_path, params: @credentials.merge(bad)
          assert_response 422
          assert_select "input[name=email]", 0
          assert_not_includes response.body, @password
        end
      end
    end
    assert Member.directory.exists?(name: "Sample")
  end

  test "pending members cannot grant themselves access or appear in public" do
    RegistrationSetting.configure!("approval")
    get new_registration_path
    assert_select "input[value='Request account']"
    assert_no_emails do
      post registration_path, params: @credentials.merge(mode: "automatic", role: "owner", email_less_status: "active",
        email: "test@example.test", verified_at: Time.current)
    end
    account = Member.pending_registration.sole
    assert_not account.login_allowed?
    assert_redirected_to new_session_path
    assert_match /waiting for admin approval/, flash[:notice]
    [root_path, members_path].each do |url|
      get url
      assert_not_includes response.body, "Reed"
    end
    get member_path(account)
    assert_response :not_found
    assert_no_difference "Session.count" do
      post session_path, params: { email: "reed", password: "wrong password" }
      assert_response 422
      assert_not_includes response.body, "waiting for admin approval"
      post session_path, params: { email: "reed", password: @password }
      assert_response 422
      assert_select ".alert", /waiting for admin approval/
      get sessions_path
      assert_redirected_to new_session_path
    end
  end

  test "owner can review an existing request even after switching mode and cannot decide twice" do
    owner = create_member(role: "owner")
    sign_in(owner)
    patch registration_settings_path, params: { mode: "approval" }
    assert_redirected_to registration_settings_path
    visitor = open_session
    visitor.post registration_path, params: @credentials
    account = Member.pending_registration.sole
    patch registration_settings_path, params: { mode: "automatic" }
    assert_not account.reload.login_allowed?
    get registration_settings_path
    assert_select ".review strong", "Reed"
    patch approve_registration_settings_path(account)
    assert_redirected_to registration_settings_path
    assert account.reload.login_allowed?
    assert_not account.verified?
    assert_equal "member", account.role
    assert_empty Member.pending_registration
    patch approve_registration_settings_path(account)
    assert_response :not_found
    delete reject_registration_settings_path(account)
    assert_response :not_found
    visitor.post session_path, params: { email: "REED", password: @password }
    visitor.assert_redirected_to root_path
    assert_equal 1, account.sessions.count
    visitor.get members_path
    visitor.assert_select "a", text: "Reed"
  end

  test "reject only removes pending requests and releases the name" do
    RegistrationSetting.configure!("approval")
    post registration_path, params: @credentials
    pending = Member.pending_registration.sole
    owner = create_member(role: "owner")
    sign_in(owner)
    delete reject_registration_settings_path(owner)
    assert_response :not_found
    assert_difference "Member.count", -1 do
      delete reject_registration_settings_path(pending)
      assert_redirected_to registration_settings_path
    end
    visitor = open_session
    visitor.post registration_path, params: @credentials
    visitor.assert_redirected_to new_session_path
    assert_not_equal pending.id, Member.pending_registration.sole.id
  end

  test "guests, ordinary members and owners before the second factor cannot review or configure" do
    RegistrationSetting.configure!("approval")
    post registration_path, params: @credentials
    account = Member.pending_registration.sole
    member = open_session
    member.sign_in(create_member)
    owner = create_member(name: "Staff", role: "owner")
    challenging = open_session
    challenging.post session_path, params: { email: owner.name, password: "correct horse battery staple" }
    challenging.assert_redirected_to new_two_factor_path
    [self, member, challenging].each do |client|
      [[:get, registration_settings_path], [:patch, registration_settings_path],
       [:patch, approve_registration_settings_path(account)], [:delete, reject_registration_settings_path(account)]].each do |verb, url|
        client.public_send(verb, url, params: { mode: "automatic" })
        client.assert_response(client == member ? :forbidden : :see_other)
      end
    end
    assert_equal "approval", Member.registration_mode
    assert_equal account, Member.pending_registration.sole
  end

  test "operator overrides fail closed and cannot be changed through the web" do
    sign_in(create_member(role: "owner"))
    patch registration_settings_path, params: { mode: "typo" }
    assert_response 422
    ENV["RUBYBOARD_REGISTRATION"] = "typo"
    assert_equal "closed", Member.registration_mode
    get registration_settings_path
    assert_select "input[name=mode]", 0
    patch registration_settings_path, params: { mode: "automatic" }
    assert_response :forbidden
    ENV["RUBYBOARD_REGISTRATION"] = "approval"
    assert_equal "approval", Member.registration_mode
  end

  test "an old signup or invite cannot bypass approval, even after a later reopening" do
    owner = create_member(role: "owner")
    _, invite = Invitation.issue!("staff@example.test", inviter: owner)
    _, signup = Invitation.issue!("public@example.test")
    RegistrationSetting.configure!("approval")
    assert_no_difference "Member.count" do
      [invite, signup].each do |token|
        post registration_path, params: @credentials.merge(token: token)
        assert_redirected_to new_registration_path
      end
      sign_in(owner)
      assert_no_emails { post invitations_path, params: { email: "new@example.test" } }
      assert_empty Invitation.all
      RegistrationSetting.configure!("open")
      assert_nil Invitation.for_token(invite)
      assert_nil Invitation.for_token(signup)
      open_session.post registration_path, params: @credentials
    end
  end

  test "owners without email still require a second factor and can use console recovery" do
    owner = Member.create!(name: "Star", role: "owner", password: @password, email_less_status: "active")
    post session_path, params: { email: "star", password: @password }
    assert_redirected_to new_two_factor_path
    assert_empty Session.all
    follow_redirect!
    post two_factor_path, params: { otp_code: ROTP::TOTP.new(css_select("#setup-key").first.text).now }
    get registration_settings_path
    assert_response :success
    owner.reload.recover_staff_access!("an entirely new passphrase")
    assert_not owner.two_factor_enabled?
    assert_empty Session.all
  end

  test "email and name logins share a throttle" do
    account = create_member
    6.times { post session_path, params: { email: account.email, password: "wrong" } }
    post session_path, params: { email: account.name.upcase, password: "correct horse battery staple" }
    assert_response :too_many_requests
  end

  test "a signed-in member can change a password without mail and all prior sessions end" do
    member = Member.create!(name: "Reed", email_less_status: "active", password: @password)
    replacement = "a long deep breath"
    change = { current_password: @password, password: replacement, password_confirmation: replacement }
    patch password_change_path, params: change
    assert_redirected_to new_session_path
    second = open_session
    [self, second].each { |client| client.post session_path, params: { email: "reed", password: @password } }
    assert_equal 2, member.sessions.count
    ["", "wrong password", @password + "\0", "é" * 37].each do |wrong|
      patch password_change_path, params: change.merge(current_password: wrong)
      assert_response 422
    end
    patch password_change_path, params: change.merge(password_confirmation: "mismatch")
    assert_response 422
    assert_equal 2, member.sessions.count
    assert_no_emails do
      patch password_change_path, params: change
      assert_redirected_to new_session_path
    end
    assert_empty member.sessions.reload
    second.get sessions_path
    second.assert_redirected_to new_session_path
    assert_not member.reload.authenticate(@password)
    assert member.authenticate(replacement)
  end

  test "owner decisions require a valid authenticity token" do
    RegistrationSetting.configure!("approval")
    post registration_path, params: @credentials
    account = Member.pending_registration.sole
    sign_in(create_member(role: "owner"))
    original = ActionController::Base.allow_forgery_protection
    begin
      ActionController::Base.allow_forgery_protection = true
      patch approve_registration_settings_path(account)
      assert_response 422
      delete reject_registration_settings_path(account)
      assert_response 422
      patch registration_settings_path, params: { mode: "automatic" }
      assert_response 422
      assert_equal "approval", Member.registration_mode
      assert_equal account, Member.pending_registration.sole
    ensure
      ActionController::Base.allow_forgery_protection = original
    end
  end
end
