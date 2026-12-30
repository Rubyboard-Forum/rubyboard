require "test_helper"

class OwnerSetupTest < ActionDispatch::IntegrationTest
  def fields(token)
    { token: token, board_name: "The Aviary", owner_name: "Jay", password: "a rather long password",
      password_confirmation: "a rather long password" }
  end

  test "a terminal code is mandatory, rotated and consumed once" do
    get owner_setup_path
    assert_response :not_found
    old = OwnerSetup.issue!
    token = OwnerSetup.issue!
    get owner_setup_path
    assert_response :success
    assert_not_includes response.body, token
    post owner_setup_path, params: fields(old)
    assert_response :unprocessable_content
    assert_empty Member.all
    post owner_setup_path, params: fields(token).merge(password_confirmation: "wrong")
    assert_response :unprocessable_content
    assert_empty Member.all
    assert_empty BoardSetting.all
    post owner_setup_path, params: fields(token)
    assert_redirected_to new_session_path
    assert_equal "The Aviary", BoardSetting.current.name
    assert Member.sole.staff?
    assert_empty Session.all
    post owner_setup_path, params: fields(token)
    assert_response :not_found
    assert_raises(OwnerSetup::Invalid) { OwnerSetup.issue! }
  end

  test "the wizard checks a code without consuming it or authorizing a different code" do
    token = OwnerSetup.issue!
    get owner_setup_path(language: "es-ES")
    assert_response :ok
    assert_select "html[lang=es-ES]"
    assert_select "form[action=?] section", owner_setup_path, count: 3
    assert_select "button#finish", "Crear foro"
    assert_select "input[type=password][autocomplete=new-password]", count: 2
    assert_select "input#token[value]", count: 0
    assert_equal "no-store", response.headers["Cache-Control"]

    post verify_owner_setup_path, params: { token: token }
    assert_response :no_content
    assert_empty response.body
    assert_empty Member.all
    assert OwnerSetup.exists?(1)
    post owner_setup_path, params: fields("not the checked code")
    assert_response :unprocessable_content
    assert_empty Member.all
    post owner_setup_path, params: fields(token)
    assert_redirected_to new_session_path
    post verify_owner_setup_path, params: { token: token }
    assert_response :not_found
  end

  test "setup ignores URL credentials and rejects non-scalar fields" do
    code = OwnerSetup.issue!
    post verify_owner_setup_path(token: code)
    assert_response :unprocessable_content
    post owner_setup_path(token: code), params: fields(code).except(:token)
    assert_response :unprocessable_content
    assert_not_includes response.body, code
    post owner_setup_path, params: fields(code).merge(password: ["a rather long password"])
    assert_response :unprocessable_content
    post owner_setup_path, params: fields(code).merge(owner_name: ["unexpected"])
    assert_response :bad_request
    assert_empty Member.all
    assert_empty BoardSetting.all
  end

  test "expiry prevents setup and normal sign-in always requires owner second factor" do
    token = OwnerSetup.issue!
    travel 31.minutes do
      post owner_setup_path, params: fields(token)
      assert_response :unprocessable_content
    end
    post owner_setup_path, params: fields(OwnerSetup.issue!)
    post session_path, params: { email: "Jay", password: fields(nil)[:password] }
    assert_redirected_to new_two_factor_path
    get "/up"
    assert_response :success
    assert_empty response.body
  end
end
