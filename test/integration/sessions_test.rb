require "test_helper"

class SessionsTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member
  end

  test "an unknown, suspended or unverified account gets the same response" do
    bad = [create_member(name: "notyet", verified_at: nil), create_member(name: "suspended", suspended_at: Time.current)]
    assert_no_difference "Session.count" do
      (bad.map(&:email) + ["unknown@example.test"]).each do |address|
        post session_path, params: { email: address, password: "correct horse battery staple" }
        assert_response 422
        assert_select ".alert", "Check your member name or email and password."
      end
      sign_in(@member, password: "not the right one")
      assert_response 422
      assert_select ".alert", "Check your member name or email and password."
    end
  end

  test "two browsers can sign in and a member can retire one device" do
    post session_path, params: { email: "  READER@example.test ", password: "correct horse battery staple" }
    first = Session.last
    separate = open_session
    separate.sign_in(@member)
    get sessions_path
    assert_select ".device", 2
    assert_select ".device", text: /this device/, count: 1
    assert_not_includes response.body, first.token_digest
    assert_equal "strict-origin", response.headers["Referrer-Policy"]
    delete device_path(Session.last)
    assert_redirected_to sessions_path
    separate.get sessions_path
    separate.assert_redirected_to new_session_path
    get sessions_path
    assert_select ".device", 1
    assert_equal first.id, @member.sessions.sole.id
  end

  test "device revocation cannot affect a different account" do
    other = create_member(name: "other")
    separate = open_session
    separate.sign_in(other)
    sign_in(@member)
    assert_no_difference "Session.count" do
      delete device_path(other.sessions.sole)
      assert_response :not_found
    end
    separate.get sessions_path
    separate.assert_response :success
  end

  test "sign out everywhere invalidates all copies" do
    sign_in(@member)
    other = open_session
    other.sign_in(@member)
    assert_difference "Session.count", -2 do
      delete revoke_all_devices_path
    end
    [self, other].each do |client|
      client.get sessions_path
      client.assert_redirected_to new_session_path
    end
  end

  test "signing out invalidates the previous browser cookie" do
    get new_session_path
    sign_in(@member)
    cookie = cookies["_rubyboard_session"]
    assert cookie.present?
    assert_difference("Session.count", -1) { delete session_path }
    cookies["_rubyboard_session"] = cookie
    get sessions_path
    assert_redirected_to new_session_path
  end

  test "suspension and staff promotion revoke a browser immediately" do
    sign_in(@member)
    @member.update!(suspended_at: Time.current)
    @member.update!(suspended_at: nil)
    get sessions_path
    assert_redirected_to new_session_path
    sign_in(@member)
    @member.update!(role: "owner")
    get invitations_path
    assert_redirected_to new_session_path
    assert_empty @member.sessions.reload
  end

  test "a login expires even when the original cookie survives" do
    sign_in(@member)
    Session.last.update_column(:created_at, 31.days.ago)
    get sessions_path
    assert_redirected_to new_session_path
  end

  test "sign in attempts use a normalized address limit" do
    6.times { sign_in(@member, password: "invalid") }
    post session_path, params: { email: @member.email.upcase, password: "invalid" }
    assert_response :too_many_requests
    assert_equal "300", response.headers["Retry-After"]
    travel 6.minutes do
      sign_in(@member)
      assert_redirected_to root_path
    end
  end

  test "whitespace, NUL and long multibyte passwords fail without exceptions" do
    [" " * 13, "ab\0cdefghijklmn", "é" * 37].each do |bad|
      assert_not @member.update(password: bad)
      assert @member.errors.include?(:password)
      assert @member.reload.authenticate("correct horse battery staple")
      sign_in(@member, password: bad)
      assert_response 422
    end
  end

  test "duplicate handles and addresses are rejected at the database boundary" do
    other = create_member(name: "different")
    [:name, :email].each do |key|
      assert_database_error(ActiveRecord::RecordNotUnique) { other.update_column(key, @member.public_send(key).upcase) }
      other.reload
    end
  end
end
