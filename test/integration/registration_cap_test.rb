require "test_helper"

class RegistrationCapTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @override = ENV.delete("RUBYBOARD_REGISTRATION")
    travel_to Time.utc(2031, 4, 9, 23, 58)
    @owner = create_member(role: "owner")
    @credentials = { name: "Reed", password: "passphrase for a test", password_confirmation: "passphrase for a test" }
  end

  teardown do
    ENV["RUBYBOARD_REGISTRATION"] = @override
  end

  test "only an owner may configure the limit and invalid input cannot change mode or retire a link" do
    _, link = Invitation.issue!("river@example.test")
    member = open_session
    member.sign_in(create_member(name: "Stan"))
    member.patch registration_settings_path, params: { mode: "automatic", daily_limit: 5 }
    member.assert_response :forbidden
    sign_in(@owner)
    get registration_settings_path
    assert_select "input[name=daily_limit][min='0'][value='0']"
    ["", "-1", "1.5", "bogus", "2147483648", ["5"]].each do |bad|
      patch registration_settings_path, params: { mode: "automatic", daily_limit: bad }
      assert_response :unprocessable_content
      assert_select ".alert", /Daily limit/
      assert_equal "open", Member.registration_mode
      assert_equal 0, RegistrationSetting.daily_limit
      assert Invitation.for_token(link)
    end
    patch registration_settings_path, params: { mode: "open", daily_limit: "2" }
    assert_redirected_to registration_settings_path
    follow_redirect!
    assert_select "input[name=daily_limit][value='2']"
    assert_select "p", /0 of 2/
    ENV["RUBYBOARD_REGISTRATION"] = "approval"
    get registration_settings_path
    assert_select "input[name=daily_limit]", 0
    patch registration_settings_path, params: { mode: "automatic", daily_limit: 0 }
    assert_response :forbidden
    assert_equal 2, RegistrationSetting.daily_limit
    assert_equal "approval", Member.registration_mode
  end

  test "pending signups stay counted after rejection and the next UTC day opens automatically" do
    BoardSetting.current.update!(time_zone: "Hawaii")
    RegistrationSetting.configure!("approval", daily_limit: 1)
    post registration_path, params: @credentials.merge(password_confirmation: "wrong")
    assert_response :unprocessable_content
    assert_equal 0, RegistrationCount.used
    post registration_path, params: @credentials
    assert_redirected_to new_session_path
    admin = open_session
    admin.sign_in(@owner)
    admin.delete reject_registration_settings_path(Member.pending_registration.sole)
    assert_empty Member.pending_registration
    admin.get registration_settings_path
    admin.assert_select "p", /1 of 1/
    admin.patch registration_settings_path, params: { mode: "automatic" }
    assert_equal 1, RegistrationSetting.daily_limit
    get new_registration_path
    assert_select "p", /midnight UTC/
    assert_select "input[name=name]", 0
    assert_no_difference "Member.count" do
      post registration_path, params: @credentials.merge(daily_limit: "0")
      assert_response :unprocessable_content
      assert_select "p", /midnight UTC/
    end
    travel_to Time.utc(2031, 4, 10)
    assert_equal 0, RegistrationCount.used
    post registration_path, params: @credentials
    assert_redirected_to new_session_path
    assert Member.find_by!(name: "Reed").login_allowed?
    assert_equal [1, 1], RegistrationCount.where(day: Date.new(2031, 4, 9)..Date.new(2031, 4, 10)).order(:day).pluck(:registrations)
  end

  test "full boards send no sign-up mail and leave public and staff links usable until expiry" do
    RegistrationSetting.configure!("open", daily_limit: 1)
    _, signup = Invitation.issue!("first@example.test")
    _, other = Invitation.issue!("other@example.test")
    invite, token = Invitation.issue!("guest@example.test", inviter: @owner)
    assert_equal 0, RegistrationCount.used
    post registration_path, params: @credentials.merge(token: signup)
    assert_redirected_to new_session_path
    assert RegistrationCount.full?
    admin = open_session
    admin.sign_in(@owner)
    assert_no_emails do
      ["first@example.test", "other@example.test", "new@example.test"].each do |email|
        post verification_path, params: { email: email }
        assert_redirected_to new_registration_path
      end
      admin.post invitations_path, params: { email: invite.email }
      admin.assert_redirected_to invitations_path
      admin.follow_redirect!
      admin.assert_select "p", /midnight UTC/
      admin.assert_select "input[name=email]", 0
      admin.assert_select "form[action=?]", invitation_path(invite)
    end
    [token, other].each do |link|
      get new_registration_path(token: link)
      assert_select "p", /reopen the same link/
      assert_select "input[name=token]", 0
      assert_no_difference "Member.count" do
        post registration_path, params: @credentials.merge(name: "River", token: link)
        assert_response :unprocessable_content
      end
      assert Invitation.for_token(link)
    end
    assert_equal 2, Invitation.count
    RegistrationSetting.configure!("invite")
    travel_to Time.utc(2031, 4, 10)
    post registration_path, params: @credentials.merge(name: "River", token: token)
    assert_redirected_to new_session_path
    assert_nil Invitation.for_token(token)
    assert RegistrationCount.full?
  end

  test "setting a limit partway through the day counts earlier signups and zero reopens immediately" do
    RegistrationSetting.configure!("automatic")
    post registration_path, params: @credentials
    post registration_path, params: @credentials.merge(name: "Robin")
    assert_equal 2, RegistrationCount.used
    RegistrationSetting.configure!("automatic", daily_limit: 1)
    assert RegistrationCount.full?
    RegistrationSetting.configure!("closed")
    get new_registration_path
    assert_select "p", /Registration is closed/
    RegistrationSetting.configure!("automatic", daily_limit: 0)
    post registration_path, params: @credentials.merge(name: "River")
    assert_redirected_to new_session_path
    assert_equal 3, RegistrationCount.used
  end
end
