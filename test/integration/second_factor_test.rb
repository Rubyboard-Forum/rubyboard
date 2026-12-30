require "test_helper"

class SecondFactorTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @owner = create_member(name: "opal", email: "opal@example.org", role: "owner", password: PASSWORD)
  end

  test "password alone grants no session and unconfirmed setup never becomes active" do
    get new_two_factor_path
    assert_redirected_to new_session_path
    challenge
    get sessions_path
    assert_redirected_to new_session_path
    post two_factor_path, params: { otp_code: "not a code" }
    assert_response 422
    assert_select "#setup-key", text: @key
    assert_not @owner.reload.two_factor_enabled?
    assert_match(/no-store/, response.headers.fetch("Cache-Control"))
  end

  test "an HTML client with a wildcard accept header can finish setup but JSON cannot" do
    challenge
    headers = { "Accept" => "*/*" }
    get new_two_factor_path, headers: headers
    assert_response :success
    assert_equal "text/html", response.media_type
    assert_select "#setup-key", text: @key
    get new_two_factor_path(format: :json)
    assert_response :not_acceptable
    assert_not_includes response.body, @key
    post two_factor_path(format: :json), params: { otp_code: @totp.now }
    assert_response :not_acceptable
    assert_not @owner.reload.two_factor_enabled?
    post two_factor_path, headers: headers, params: { otp_code: @totp.now }
    assert_response :success
    assert_select "#recovery-codes li", count: 8
  end

  test "enrolment keeps the code local and never displays it after confirmation" do
    BoardSetting.current.update!(name: "Club: Ámbar & Co.")
    challenge
    assert_select "svg.authenticator-qr[role=img] path[d]"
    assert_select "img[src*='otp'], a[href^='otpauth']", count: 0
    assert_not_includes response.body, "otpauth://"
    assert_equal "strict-origin", response.headers["Referrer-Policy"]
    post two_factor_path(otp_code: @totp.now)
    assert_response :unprocessable_content
    assert_select "#setup-key", text: @key
    post two_factor_path, params: { otp_code: @totp.now }
    assert_response :success
    assert_select "#recovery-codes li", count: 8
    assert_select "button[data-print]"
    assert_select "svg.authenticator-qr, #setup-key", count: 0
    assert_not_includes response.body, @key
    assert_equal "no-referrer", response.headers["Referrer-Policy"]
    challenge(open_session)
  end

  test "secrets are encrypted, recovery codes are shown once and used once" do
    enrol
    assert_not_includes @owner.reload.otp_secret_before_type_cast, @key
    assert_equal 8, @owner.otp_recovery_digests.uniq.size
    assert_not_includes @owner.otp_recovery_digests.to_s, @codes.first.delete("-")
    get sessions_path
    assert_response :success
    assert_not_includes response.body, @key
    assert_not_includes response.body, @codes.first

    other = open_session
    challenge(other)
    other.post two_factor_path, params: { otp_code: @codes.first }
    other.assert_redirected_to root_path
    assert_equal 7, @owner.reload.otp_recovery_digests.size
    fresh = open_session
    challenge(fresh)
    fresh.post two_factor_path, params: { otp_code: @codes.first }
    fresh.assert_response 422
    fresh.get sessions_path
    fresh.assert_redirected_to new_session_path
  end

  test "a used authenticator code cannot open another session" do
    freeze_time do
      enrol
      other = open_session
      challenge(other)
      other.post two_factor_path, params: { otp_code: @totp.now }
      other.assert_response 422
    end

    travel 1.minute do
      other = open_session
      challenge(other)
      other.post two_factor_path, params: { otp_code: @totp.now }
      other.assert_redirected_to root_path
    end
  end

  test "an expired challenge cannot enrol a key" do
    challenge
    travel 6.minutes do
      post two_factor_path, params: { otp_code: @totp.now }
      assert_redirected_to new_session_path
      assert_not @owner.reload.two_factor_enabled?
    end
  end

  test "restarting a challenge does not reset the attempt limit" do
    challenge
    5.times do
      post two_factor_path, params: { otp_code: "invalid" }
      assert_response 422
    end
    other = open_session
    challenge(other)
    other.post two_factor_path, params: { otp_code: @totp.now }
    other.assert_response :too_many_requests
    assert_equal "300", other.response.headers["Retry-After"]
    other.assert_select ".alert", /Too many attempts/
    assert_not @owner.reload.two_factor_enabled?
  end

  test "replacing a password does not turn off two-step verification" do
    enrol
    @owner.update!(password: "a different password")
    assert @owner.reload.two_factor_enabled?
    get sessions_path
    assert_redirected_to new_session_path
    other = open_session
    challenge(other, password: "a different password")
    other.get sessions_path
    other.assert_redirected_to new_session_path
  end

  test "a newer password challenge invalidates the first setup tab" do
    challenge
    first = @totp
    challenge(open_session)
    post two_factor_path, params: { otp_code: first.now }
    assert_redirected_to new_session_path
    assert_not @owner.reload.two_factor_enabled?
  end

  test "suspension cancels setup" do
    challenge
    @owner.update!(suspended_at: Time.current)
    post two_factor_path, params: { otp_code: @totp.now }
    assert_redirected_to new_session_path
    assert_not @owner.reload.two_factor_enabled?
  end

  test "last owner recovery invalidates old sessions, credentials, codes and pending challenges" do
    enrol
    pending = open_session
    challenge(pending)
    @owner.reload
    token = @owner.issue_recovery_token!
    assert_raises(ArgumentError) { @owner.recover_staff_access!(PASSWORD) }
    assert @owner.reload.two_factor_enabled?
    @owner.recover_staff_access!("an entirely new owner password")
    assert_not @owner.reload.authenticate(PASSWORD)
    assert_not @owner.two_factor_enabled?
    assert_empty @owner.otp_recovery_digests
    assert_nil Member.recovery_for(token)
    get sessions_path
    assert_redirected_to new_session_path
    pending.post two_factor_path, params: { otp_code: @codes.first }
    pending.assert_redirected_to new_session_path
    old_key = @key
    challenge(open_session, password: "an entirely new owner password")
    assert_not_equal old_key, @key
  end

  private

  def challenge(browser = self, password: PASSWORD)
    browser.post session_path, params: { email: @owner.email, password: password }
    browser.assert_redirected_to new_two_factor_path
    browser.get new_two_factor_path
    browser.assert_response :success
    if @owner.reload.two_factor_enabled?
      browser.assert_select "#setup-key", 0
    else
      @key = browser.css_select("#setup-key").first.text
      @totp = ROTP::TOTP.new(@key)
    end
  end

  def enrol
    challenge
    post two_factor_path, params: { otp_code: @totp.now }
    assert_response :success
    assert_match(/no-store/, response.headers.fetch("Cache-Control"))
    @codes = css_select("#recovery-codes code").map(&:text)
    assert_equal 8, @codes.uniq.size
    assert_equal @key, @owner.reload.otp_secret
  end
end
