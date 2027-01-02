require "test_helper"

class RegistrationDefaultsTest < ActionDispatch::IntegrationTest
  setup do
    @registration = ENV.delete("RUBYBOARD_REGISTRATION")
    @host = ENV["RUBYBOARD_SMTP_HOST"]
    @mail = ActionMailer::Base.perform_deliveries
    ENV["RUBYBOARD_SMTP_HOST"] = "smtp.example.test"
    assert_equal :test, ActionMailer::Base.delivery_method
  end

  teardown do
    ENV["RUBYBOARD_REGISTRATION"] = @registration
    ENV["RUBYBOARD_SMTP_HOST"] = @host
    ActionMailer::Base.perform_deliveries = @mail
  end

  test "fresh setup offers email verification when the server can send" do
    token = OwnerSetup.issue!
    get owner_setup_path
    assert_select "input[type=checkbox][name=email_signup][checked]"
    assert_empty RegistrationSetting.all
    post owner_setup_path, params: fields(token).merge(email_signup: "1")
    assert_redirected_to new_session_path
    assert_equal "open", RegistrationSetting.sole.mode
    assert Member.sole.staff?
    assert_empty ActionMailer::Base.deliveries
  end

  test "the owner can keep registration closed and an invalid form remembers that choice" do
    token = OwnerSetup.issue!
    details = fields(token).merge(email_signup: "0")
    post owner_setup_path, params: details.merge(password_confirmation: "wrong")
    assert_response :unprocessable_content
    assert_select "input[type=checkbox][name=email_signup][checked]", 0
    assert_empty RegistrationSetting.all
    post owner_setup_path, params: details
    assert_equal "closed", RegistrationSetting.sole.mode
  end

  test "a stale submission never changes an existing policy" do
    token = OwnerSetup.issue!
    get owner_setup_path
    RegistrationSetting.configure!("approval", daily_limit: 12, approval_question: "Where are you from?")
    get owner_setup_path
    assert_select "input[name=email_signup]", 0
    post owner_setup_path, params: fields(token).merge(email_signup: "1")
    assert_redirected_to new_session_path
    assert_equal "approval", RegistrationSetting.current
    assert_equal 12, RegistrationSetting.daily_limit
    assert_equal "Where are you from?", RegistrationSetting.approval_question
  end

  test "a previously closed board stays closed" do
    RegistrationSetting.configure!("closed")
    post owner_setup_path, params: fields(OwnerSetup.issue!).merge(email_signup: "1")
    assert_equal "closed", RegistrationSetting.current
  end

  test "the owner form cannot override a server-managed registration policy" do
    ENV["RUBYBOARD_REGISTRATION"] = "automatic"
    token = OwnerSetup.issue!
    get owner_setup_path
    assert_select "input[name=email_signup]", 0
    post owner_setup_path, params: fields(token).merge(email_signup: "1")
    assert_equal "automatic", RegistrationSetting.current
    assert_empty RegistrationSetting.all
  end

  test "missing SMTP gives no email option even if a stale browser submits it" do
    ENV.delete("RUBYBOARD_SMTP_HOST")
    ActionMailer::Base.perform_deliveries = false
    token = OwnerSetup.issue!
    get owner_setup_path
    assert_select "input[name=email_signup]", 0
    post owner_setup_path, params: fields(token).merge(email_signup: "1")
    assert_equal "closed", RegistrationSetting.current
    assert_empty RegistrationSetting.all
  end

  test "the owner sees the reason for the missing options in either language" do
    owner = create_member(role: "owner")
    sign_in(owner)
    ActionMailer::Base.perform_deliveries = false
    %w[en es-ES].each do |language|
      owner.update!(locale: language)
      get registration_settings_path
      assert_response :ok
      assert_select "p", text: I18n.t("signup_review.mail_missing", locale: language)
      %w[open invite].each { |mode| assert_select "input[name=mode][value=?]", mode, count: 0 }
      %w[automatic approval code code_approval closed].each do |mode|
        assert_select "input[name=mode][value=?]", mode
      end
    end
    ActionMailer::Base.perform_deliveries = true
    get registration_settings_path
    assert_select "input[name=mode][value=open]"
    assert_select "input[name=mode][value=invite]"
  end

  private

  def fields(token)
    password = SecureRandom.hex(16)
    { token: token, board_name: "The Aviary", owner_name: "Jay", password: password, password_confirmation: password }
  end
end
