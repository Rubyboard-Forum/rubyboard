require "test_helper"

class PersonalArchiveGuidanceTest < ActionDispatch::IntegrationTest
  setup do
    @delivery = ActionMailer::Base.perform_deliveries
    ActionMailer::Base.perform_deliveries = true
    @member = create_member(name: "Ana")
  end

  teardown { ActionMailer::Base.perform_deliveries = @delivery }

  test "guest FAQ offers usable recovery links and no unavailable email reset" do
    get faq_path
    assert_response :success
    assert_select ".board-faq a[href=?]", faq_path(help: "password", anchor: "password-help")
    assert_select "#password-help[open]", count: 0
    get faq_path(help: "password")
    assert_select "#password-help[open]"
    assert_select "#password-help a[href=?]", new_password_recovery_path
    assert_select "#password-help a[href=?]", new_password_path
    assert_select "#password-help a[href^='mailto:']", count: 0
    assert_select "#password-help", /usual support channel/
    ActionMailer::Base.perform_deliveries = false
    get faq_path
    assert_select "#password-help a[href=?]", new_password_recovery_path
    assert_select "#password-help a[href=?]", new_password_path, count: 0
    assert_select "#password-help", text: /verified email/, count: 0
  end

  test "signed-in help explains recovery in another window and avoids guest-only links" do
    code = @member.issue_password_recovery_codes!.first
    sign_in @member
    [personal_export_path, faq_path].each do |path|
      get path
      assert_response :success
      assert_select "details", /private browser window/
      assert_select "details strong", "Use a password recovery code"
      assert_select "details strong", "Forgot password?"
      assert_select "details", /signs you out on all devices/
      assert_select "a[href=?]", new_password_recovery_path, count: 0
      assert_select "a[href=?]", new_password_path, count: 0
      assert_not_includes response.body, @member.email
      assert_not_includes response.body, code
    end
    ActionMailer::Base.perform_deliveries = false
    get personal_export_path
    assert_select "details strong", "Use a password recovery code"
    assert_select "details strong", text: "Forgot password?", count: 0
  end

  test "email-less members without codes see support in Spanish when a password fails" do
    @member.update!(email: nil, verified_at: nil, email_less_status: "active", locale: "es-ES")
    BoardSetting.current.update!(abuse_contact_email: "independent@example.test")
    post session_path, params: { email: @member.name, password: "correct horse battery staple" }
    get personal_export_path
    assert_select "details[open]", count: 0
    post personal_export_path, params: { current_password: "forgotten password", previous_text: "1" }
    assert_response :unprocessable_content
    assert_select ".alert", "Comprueba tu contraseña actual."
    assert_select "input[name=previous_text][checked]"
    assert_select "details[open]", /No te quedan códigos/
    assert_select "details[open] a[href='mailto:independent@example.test']"
    assert_select "details[open]", /verificar tu identidad/
    assert_select "details[open]", /Nunca envíes contraseñas/
    assert_no_match(/correo verificada|ventana privada|translation_missing|forgotten password/, response.body)
    @member.issue_password_recovery_codes!
    get faq_path
    assert_select "#password-help", /ventana privada/
    assert_select "#password-help", /código sin usar/
    assert_select "#password-help", text: /correo verificada/, count: 0
    assert_select "#password-help a[href=?]", new_password_recovery_path, count: 0
  end
end
