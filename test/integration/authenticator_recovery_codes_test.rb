require "test_helper"

class AuthenticatorRecoveryCodesTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @owner = create_member(name: "Owner", role: "owner")
  end

  test "only a signed-in enrolled owner can see or replace authenticator recovery codes" do
    get authenticator_recovery_codes_path
    assert_redirected_to new_session_path
    post session_path, params: { email: @owner.email, password: PASSWORD }
    assert_redirected_to new_two_factor_path
    get authenticator_recovery_codes_path
    assert_redirected_to new_session_path
    post authenticator_recovery_codes_path, params: rotation("123456")
    assert_redirected_to new_session_path
    assert_not @owner.reload.two_factor_enabled?

    reader = create_member(otp_secret: ROTP::Base32.random)
    browser = open_session
    browser.sign_in(reader)
    browser.get edit_profile_path
    browser.assert_select "a[href=?]", authenticator_recovery_codes_path, count: 0
    browser.assert_select "a[href=?]", password_recovery_codes_path, text: "Password recovery codes"
    browser.get authenticator_recovery_codes_path
    browser.assert_response :forbidden
    browser.post authenticator_recovery_codes_path, params: rotation(ROTP::TOTP.new(reader.otp_secret).now)
    browser.assert_response :forbidden
    assert_empty reader.reload.otp_recovery_digests
    assert_nil reader.last_otp_at
  end

  test "rotation consumes a fresh authenticator code and replaces only the authenticator recovery sheet" do
    freeze_time
    old_codes = enrol
    password_code = @owner.issue_password_recovery_codes!.first
    original_password_digests = @owner.password_recovery_digests
    original_otp_digests = @owner.otp_recovery_digests
    original_secret = @owner.otp_secret_before_type_cast

    get edit_profile_path
    assert_select "a[href=?]", authenticator_recovery_codes_path, text: "Authenticator recovery codes"
    assert_select "a[href=?]", password_recovery_codes_path, text: "Password recovery codes"
    assert_includes response.body, "8 unused authenticator recovery codes"
    get authenticator_recovery_codes_path
    assert_select "form[method=post][action=?]", authenticator_recovery_codes_path do
      assert_select "input[name=current_password][type=password][required]"
      assert_select "input[name=otp_code][autocomplete=one-time-code][required]"
    end
    refute_includes response.body, old_codes.first

    post authenticator_recovery_codes_path, params: rotation(@totp.now)
    assert_response :unprocessable_content
    assert_equal original_otp_digests, @owner.reload.otp_recovery_digests

    travel 1.minute
    code = @totp.now
    post authenticator_recovery_codes_path, params: rotation(code)
    assert_response :ok
    assert_equal "private, no-store", response.headers.fetch("Cache-Control")
    assert_equal "no-referrer", response.headers.fetch("Referrer-Policy")
    assert_select "title", /Save your authenticator recovery codes/
    assert_select "body.recovery-print-view"
    assert_select "meta[name=robots][content='noindex, nofollow']"
    assert_select "body > header", count: 0
    assert_select "button[data-print]", text: "Print or save as PDF"
    assert_select "a[href=?]", edit_profile_path, text: "Edit profile"
    codes = css_select("#recovery-codes code").map(&:text)
    assert_equal 8, codes.uniq.size
    assert_empty codes & old_codes
    assert_equal codes.map { |value| Digest::SHA256.hexdigest(value.delete("-")) }, @owner.reload.otp_recovery_digests
    assert_equal original_password_digests, @owner.password_recovery_digests
    assert_equal original_secret, @owner.otp_secret_before_type_cast
    refute_includes response.body, password_code
    refute_includes response.body, @totp.secret

    get authenticator_recovery_codes_path
    assert_select "#recovery-codes", count: 0
    refute_includes response.body, codes.first
    post authenticator_recovery_codes_path, params: rotation(code)
    assert_response :unprocessable_content
    refute_includes response.body, codes.first

    browser = open_session
    browser.post session_path, params: { email: @owner.email, password: PASSWORD }
    browser.assert_redirected_to new_two_factor_path
    [old_codes.first, password_code, code].each do |invalid_code|
      browser.post two_factor_path, params: { otp_code: invalid_code }
      browser.assert_response :unprocessable_content
    end
    browser.post two_factor_path, params: { otp_code: codes.first }
    browser.assert_redirected_to root_path
    get edit_profile_path
    assert_includes response.body, "7 unused authenticator recovery codes"
  end

  test "partial credentials and recovery codes cannot authorize rotation or consume an authenticator code" do
    old_codes = enrol
    password_codes = @owner.issue_password_recovery_codes!
    saved = @owner.slice(:otp_recovery_digests, :last_otp_at)

    travel 1.minute do
      [rotation(@totp.now, password: "wrong"), { current_password: PASSWORD },
        rotation(old_codes.first), rotation(password_codes.first)].each do |params|
        post authenticator_recovery_codes_path, params: params
        assert_response :unprocessable_content
        assert_select "#recovery-codes", count: 0
        assert_equal saved, @owner.reload.slice(:otp_recovery_digests, :last_otp_at)
      end
      post authenticator_recovery_codes_path, params: rotation(@totp.now)
      assert_response :ok
    end
  end

  test "credentials must be in an HTML request body" do
    enrol
    travel 1.minute do
      post authenticator_recovery_codes_path(**rotation(@totp.now))
      assert_response :unprocessable_content
      assert_select "#recovery-codes", count: 0
      post authenticator_recovery_codes_path(format: :json), params: rotation(@totp.now)
      assert_response :not_acceptable
      post authenticator_recovery_codes_path, params: rotation(@totp.now)
      assert_response :ok
    end
  end

  test "a restored owner can sign in with the preserved authenticator and replace an empty set in Spanish" do
    @owner.update!(locale: "es-ES")
    enrol
    @owner.sessions.delete_all
    @owner.update_columns(otp_recovery_digests: [], password_recovery_digests: [])

    get authenticator_recovery_codes_path
    assert_redirected_to new_session_path
    travel 1.minute do
      sign_in(@owner)
      assert_redirected_to root_path
      get edit_profile_path
      assert_select "a[href=?]", authenticator_recovery_codes_path, text: "Códigos de recuperación del autenticador"
      assert_select "a[href=?]", password_recovery_codes_path, text: "Códigos de recuperación de contraseña"
      assert_includes response.body, "0 códigos de recuperación del autenticador sin usar"
      get authenticator_recovery_codes_path
      assert_select "html[lang=es-ES]"
      assert_select "h1", "Códigos de recuperación del autenticador"
      assert_select "label[for=otp_code]", "Código de seis dígitos del autenticador"
    end
    travel 2.minutes do
      post authenticator_recovery_codes_path, params: rotation(@totp.now)
      assert_response :ok
      assert_select "title", /Guarda tus códigos de recuperación del autenticador/
      assert_select "#recovery-codes li", count: 8
      assert_empty @owner.reload.password_recovery_digests
    end
  end

  test "a cached login is rejected after session revocation" do
    enrol
    stale_owner = Member.find(@owner.id)
    stale_login = stale_owner.sessions.sole
    saved = @owner.slice(:otp_recovery_digests, :last_otp_at)
    @owner.with_lock { @owner.revoke_sessions! }
    travel 1.minute do
      assert_raises ForumWrite::Forbidden do
        stale_owner.rotate_authenticator_recovery_codes!(password: PASSWORD, code: @totp.now, login: stale_login)
      end
      post authenticator_recovery_codes_path, params: rotation(@totp.now)
      assert_redirected_to new_session_path
      assert_equal saved, @owner.reload.slice(:otp_recovery_digests, :last_otp_at)
    end
  end

  test "the account limit follows an owner across sessions" do
    codes = enrol
    browser = open_session
    browser.post session_path, params: { email: @owner.email, password: PASSWORD }
    browser.post two_factor_path, params: { otp_code: codes.first }
    browser.assert_redirected_to root_path
    saved = @owner.reload.slice(:otp_recovery_digests, :last_otp_at)

    5.times do
      post authenticator_recovery_codes_path, params: rotation("bad")
      assert_response :unprocessable_content
    end
    travel 1.minute do
      browser.post authenticator_recovery_codes_path, params: rotation(@totp.now)
      browser.assert_response :too_many_requests
      assert_equal "300", browser.response.headers["Retry-After"]
      assert_equal saved, @owner.reload.slice(:otp_recovery_digests, :last_otp_at)
    end
  end

  private

  def enrol
    sign_in(@owner)
    assert_response :ok
    @totp = ROTP::TOTP.new(@owner.reload.otp_secret)
    css_select("#recovery-codes code").map(&:text)
  end

  def rotation(code, password: PASSWORD)
    { current_password: password, otp_code: code }
  end
end

class AuthenticatorRecoveryCodesRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  test "concurrent rotations cannot both use the same authenticator code" do
    owner = create_member(name: "Owner#{SecureRandom.hex(5)}", role: "owner")
    first = open_session
    first.sign_in(owner)
    first.assert_response :ok
    second = open_session
    second.post session_path, params: { email: owner.email, password: AuthenticatorRecoveryCodesTest::PASSWORD }
    second.post two_factor_path, params: { otp_code: first.css_select("#recovery-codes code").first.text }
    second.assert_redirected_to root_path
    totp = ROTP::TOTP.new(owner.reload.otp_secret)

    travel 1.minute do
      ready = Queue.new
      start = Queue.new
      attempts = [first, second].map do |browser|
        Thread.new do
          ready.push(true)
          start.pop
          browser.post authenticator_recovery_codes_path, params: {
            current_password: AuthenticatorRecoveryCodesTest::PASSWORD, otp_code: totp.now
          }
          browser
        end
      end
      2.times { ready.pop }
      2.times { start.push(true) }
      results = attempts.map(&:value)
      assert_equal [200, 422], results.map { |browser| browser.response.status }.sort
      winner = results.find { |browser| browser.response.ok? }
      codes = winner.css_select("#recovery-codes code").map(&:text)
      assert_equal 8, codes.uniq.size
      assert_equal codes.map { |code| Digest::SHA256.hexdigest(code.delete("-")) }, owner.reload.otp_recovery_digests
    end
  ensure
    owner&.destroy!
  end
end
