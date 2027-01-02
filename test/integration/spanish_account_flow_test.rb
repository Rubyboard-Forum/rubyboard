require "test_helper"

class SpanishAccountFlowTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @override = ENV.delete("RUBYBOARD_REGISTRATION")
    @password = "correct horse battery staple"
    @replacement = "replacement good password"
  end

  teardown { ENV["RUBYBOARD_REGISTRATION"] = @override }

  test "a command-line installation accepts its existing keyword arguments" do
    OwnerSetup.install!(token: OwnerSetup.issue!, owner_name: "Keeper", password: @password,
      password_confirmation: @password, board_name: "Club", tagline: "Restoration")
    assert_equal "en", Member.find_by!(name: "Keeper").locale
    assert_not OwnerSetup.exists?
  end

  test "explicit guest language survives email-less registration and recovery while unchanged defaults remain English" do
    RegistrationSetting.configure!("automatic")
    get new_registration_path
    assert_select "html[lang=en]"
    assert_select "h1", "Create account"
    get new_registration_path(language: "unsupported")
    assert_select "html[lang=en]"
    get new_registration_path(language: "es-ES")
    assert_select "html[lang=es-ES]"
    assert_select "h1", "Crear cuenta"
    assert_select "strong", "No necesitas correo electrónico."
    assert_select "label", "Crear códigos imprimibles de recuperación de contraseña"
    assert_select "input[name=save_recovery_codes][checked]"
    assert_select "input[name=email]", count: 0
    get new_session_path
    assert_select "html[lang=es-ES]"
    get new_registration_path
    assert_no_emails do
      post registration_path, params: { name: "Joiner", password: "short", password_confirmation: "short", save_recovery_codes: "1" }
      assert_response :unprocessable_content
      assert_select ".alert", /Contraseña es demasiado corta/
      refute_includes response.body, "too short"
      post registration_path, params: { name: "Joiner", password: @password, password_confirmation: @password, save_recovery_codes: "1" }
      assert_response :ok
      assert_select "html[lang=es-ES]"
      assert_select "#recovery-codes li", count: 8
      assert_select "title", /Guardar códigos de recuperación de contraseña/
      assert_select "input[name=saved][required]"
      member = Member.find_by!(name: "Joiner")
      assert_equal "es-ES", member.locale
      assert_nil member.email
      code = css_select("#recovery-codes code").first.text
      get new_password_recovery_path
      assert_select "html[lang=es-ES]"
      post password_recovery_path, params: recovery(member, "rb-inventado")
      assert_response :unprocessable_content
      assert_select ".alert", /Comprueba tu nombre de usuario y tu código de recuperación/
      assert_equal 8, member.reload.password_recovery_digests.size
      post password_recovery_path, params: recovery(member, code, confirmation: "different password")
      assert_response :unprocessable_content
      assert_select ".alert", /no coincide/
      assert_equal 8, member.reload.password_recovery_digests.size
      post password_recovery_path, params: recovery(member, code)
      assert_redirected_to new_session_path
      follow_redirect!
      assert_select "html[lang=es-ES]"
      assert_select ".notice", "Tu contraseña ha cambiado. Vuelve a iniciar sesión en cada dispositivo."
      post password_recovery_path, params: recovery(member, code)
      assert_response :unprocessable_content
      assert_select ".alert", /Cada código solo se puede utilizar una vez/
      post session_path, params: { email: member.name, password: @replacement }
      assert_redirected_to root_path
      get root_path(language: "en")
      assert_select "html[lang=es-ES]"
      assert_equal "es-ES", member.reload.locale
    end
    delete session_path
    get new_session_path(language: "en")
    assert_select "html[lang=en]"
    get new_registration_path
    assert_select "html[lang=en]"
  end

  test "a staff preferred locale is used only after password verification and second-factor failures are Spanish" do
    owner = create_member(name: "Owner", role: "owner", locale: "es-ES")
    get new_session_path
    post session_path, params: { email: owner.name, password: "incorrect secret" }
    assert_response :unprocessable_content
    assert_select "html[lang=en]"
    assert_select ".alert", "Check your member name or email and password."
    post session_path, params: { email: owner.name, password: @password }
    assert_redirected_to new_two_factor_path
    follow_redirect!
    assert_select "html[lang=es-ES]"
    assert_select "h1", "Verificación en dos pasos"
    assert_select "label[for=otp_code]", "Código de seis dígitos"
    key = css_select("#setup-key").sole.text
    post two_factor_path, params: { otp_code: "invalid" }
    assert_response :unprocessable_content
    assert_select ".alert", /Ese código no es válido o ya se ha utilizado/
    assert_not owner.reload.two_factor_enabled?
    totp = ROTP::TOTP.new(key)
    code = totp.now
    post two_factor_path, params: { otp_code: code }
    assert_response :ok
    assert_select "html[lang=es-ES]"
    assert_select "h1", "Guarda tus códigos de recuperación del segundo factor"
    assert_select "#recovery-codes li", count: 8
    second_factor_code = css_select("#recovery-codes code").first.text
    assert owner.reload.two_factor_enabled?
    delete session_path
    post session_path, params: { email: owner.name, password: @password }
    follow_redirect!
    assert_select "label[for=otp_code]", "Código del autenticador o código de recuperación"
    post two_factor_path, params: { otp_code: code }
    assert_response :unprocessable_content
    assert_select ".alert", /ya se ha utilizado/
    post two_factor_path, params: { otp_code: second_factor_code }
    assert_redirected_to root_path
    assert_equal 7, owner.reload.otp_recovery_digests.size
    delete session_path
    post session_path, params: { email: owner.name, password: @password }
    follow_redirect!
    travel 6.minutes do
      get new_two_factor_path
      assert_redirected_to new_session_path
      follow_redirect!
      assert_select "html[lang=es-ES]"
      assert_select ".alert", "Vuelve a iniciar sesión."
    end
  end

  test "Spanish account closure explains refusals, retains checks and closes only with correct confirmation" do
    member = create_member(name: "Departing", locale: "es-ES")
    sign_in(member)
    get account_closure_path
    assert_select "html[lang=es-ES]"
    delete account_closure_path, params: { confirm_name: member.name, current_password: @password }
    assert_response :unprocessable_content
    assert_select ".alert", /Confirma que entiendes/
    delete account_closure_path, params: { acknowledge: "1", confirm_name: "wrong", current_password: @password }
    assert_response :unprocessable_content
    assert_select ".alert", "Escribe tu nombre de usuario exacto para confirmar."
    delete account_closure_path, params: { acknowledge: "1", confirm_name: member.name, current_password: "bad" }
    assert_response :unprocessable_content
    assert_select ".alert", "Comprueba tu contraseña actual."
    assert_not member.reload.closed?
    delete account_closure_path, params: { acknowledge: "1", confirm_name: member.name, current_password: @password }
    assert_redirected_to root_path
    follow_redirect!
    assert_select "html[lang=es-ES]"
    assert_select ".notice", "Tu cuenta se ha cerrado."
    assert member.reload.closed?
    assert_empty member.sessions
  end

  test "Spanish verification and recovery emails use the test mailbox and links retain the language" do
    assert_equal :test, ActionMailer::Base.delivery_method
    RegistrationSetting.configure!("open")
    get new_registration_path(language: "es-ES")
    assert_emails 1 do
      post verification_path, params: { email: "spanish@example.test" }
      assert_redirected_to new_verification_path
    end
    follow_redirect!
    assert_select "h1", "Revisa tu correo electrónico"
    mail = ActionMailer::Base.deliveries.last
    assert_match(/Verifica tu correo electrónico/, mail.subject)
    assert_includes mail.body.decoded, "Confirma tu correo electrónico"
    assert_includes mail.body.decoded, "language=es-ES"
    link = URI.parse(mail.body.decoded.lines.map(&:strip).find { |line| line.start_with?("http") })
    get link.request_uri
    assert_select "html[lang=es-ES]"
    assert_select "input[name=token]"
    assert_select "a[lang=en][href*='token=']"
    post registration_path, params: { token: Rack::Utils.parse_query(link.query)["token"], name: "MailReader",
      password: @password, password_confirmation: @password }
    assert_redirected_to new_session_path
    member = Member.find_by!(name: "MailReader")
    assert_equal "es-ES", member.locale
    travel 61.seconds
    get new_password_path(language: "en")
    assert_emails 1 do
      post password_path, params: { email: member.email }
      assert_redirected_to new_password_path
    end
    assert_equal "If this email belongs to an active account, check your inbox for a password reset link.", flash[:notice]
    mail = ActionMailer::Base.deliveries.last
    assert_match(/Restablece tu contraseña/, mail.subject)
    assert_includes mail.body.decoded, "Utiliza este enlace"
    assert_includes mail.body.decoded, "language=es-ES"
    link = URI.parse(mail.body.decoded.lines.map(&:strip).find { |line| line.start_with?("http") })
    get link.request_uri
    assert_select "html[lang=es-ES]"
    assert_select "h1", "Restablecer contraseña"
  end

  private

  def recovery(member, code, confirmation: @replacement)
    { member_name: member.name, password_recovery_code: code, password: @replacement, password_confirmation: confirmation }
  end
end
