require "test_helper"

class AccountFormAccessibilityTest < ActionDispatch::IntegrationTest
  test "sign-in labels and errors remain accessible without exposing passwords" do
    get new_session_path(language: "es-ES")
    assert_response :success
    assert_select ".account-panel h1"
    assert_select "nav.account-language[aria-label]"
    assert_select "form.account-form .account-row", count: 2
    assert_select "label[for=email]", "Nombre de usuario o correo electrónico"
    assert_select "label[for=password]"
    assert_select "input#email[autocomplete=username][required]"
    assert_select "input#password[autocomplete=current-password][required]"

    post session_path, params: { email: "unknown", password: "do not echo this password" }
    assert_response :unprocessable_content
    assert_select "#submission-error[role=alert][tabindex='-1']"
    assert_not_includes response.body, "do not echo this password"
  end

  test "registration hints describe their fields in both languages" do
    override = ENV.delete("RUBYBOARD_REGISTRATION")
    RegistrationSetting.configure!("automatic")
    %w[en es-ES].each do |language|
      get new_registration_path(language: language)
      assert_response :success
      assert_select "form.account-form .account-row", minimum: 4
      assert_select "label[for=name]"
      assert_select "input#name[aria-describedby=name-hint]"
      assert_select "#name-hint"
      assert_select "input#password[aria-describedby=password-hint]"
      assert_select "#password-hint"
      assert_select "label[for=password_confirmation]"
      assert_select "input[name=save_recovery_codes][aria-describedby=recovery-hint]"
      assert_select "#recovery-hint"
    end
  ensure
    ENV["RUBYBOARD_REGISTRATION"] = override
  end

  test "recovery and claim forms have labelled secrets and no secret values" do
    get new_password_recovery_path
    assert_select "label[for=member_name]"
    assert_select "label[for=password_recovery_code]"
    assert_select "input#password_recovery_code[type=password][autocomplete=off]"
    get new_archive_claim_path
    assert_select "label[for=claim_code]"
    assert_select "input#claim_code[autocomplete=one-time-code]"
    assert_select "input#password[aria-describedby]"
    assert_select "label[for=password_confirmation]"
  end
end
