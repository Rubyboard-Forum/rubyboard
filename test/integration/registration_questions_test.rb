require "test_helper"

class RegistrationQuestionsTest < ActionDispatch::IntegrationTest
  setup do
    @override = ENV.delete("RUBYBOARD_REGISTRATION")
    @owner = create_member(role: "owner", name: "Jan")
    @question = "Which record did you play last?"
    @password = "my four track recorder"
    @credentials = { name: "Alex", password: @password, password_confirmation: @password }
    RegistrationSetting.configure!("approval", daily_limit: 1, approval_question: @question)
  end

  teardown { ENV["RUBYBOARD_REGISTRATION"] = @override }

  test "the owner sees the original question and the private reply only until a decision" do
    get new_registration_path
    assert_select "label[for=application_answer]", @question
    reply = "<b>Darklands</b>\r\nfrom a cassette"
    post registration_path, params: @credentials.merge(question_revision: revision, application_answer: reply)
    assert_redirected_to new_session_path
    applicant = Member.pending_registration.sole
    note = RegistrationAnswer.sole
    assert_equal applicant.id, note.member_id
    assert_equal reply.delete("\r"), note.body
    assert_not_includes note.body_before_type_cast, "Darklands"
    assert_not_includes request.filtered_parameters.to_s, "Darklands"
    get registration_settings_path
    assert_not_includes response.body, "Darklands"
    visitor = open_session
    visitor.sign_in(create_member(name: "Lee"))
    visitor.get registration_settings_path
    visitor.assert_response :forbidden
    visitor.assert_not_includes visitor.response.body, "Darklands"

    sign_in(@owner)
    patch registration_settings_path, params: { mode: "automatic", approval_question: "Your favourite record?" }
    get registration_settings_path
    assert_select ".review b", @question
    assert_select ".applicant-answer", /<b>Darklands/
    assert_select ".applicant-answer b", count: 0
    assert_match(/no-store/, response.headers.fetch("Cache-Control"))
    assert_difference "RegistrationAnswer.count", -1 do
      patch approve_registration_settings_path(applicant)
      assert_redirected_to registration_settings_path
    end
    assert applicant.reload.login_allowed?
    assert_equal 1, RegistrationCount.used
  end

  test "decline forgets the reply and the pending account together" do
    get new_registration_path
    post registration_path, params: @credentials.merge(question_revision: revision, application_answer: "Jazz")
    pending = Member.pending_registration.sole
    sign_in(@owner)
    get registration_settings_path
    assert_select ".review details summary", "Decline"
    assert_select ".review details button", "Delete request from Alex"
    assert_difference ["Member.count", "RegistrationAnswer.count"], -1 do
      delete reject_registration_settings_path(pending)
    end
    assert_equal 1, RegistrationCount.used
  end

  test "a missing or malformed reply cannot spend a slot or issue recovery codes" do
    get new_registration_path
    expected = revision
    assert_select "textarea[required][maxlength='500']"
    params = @credentials.merge(save_recovery_codes: "1")
    assert_no_difference ["Member.count", "RegistrationCount.used", "RegistrationAnswer.count"] do
      post registration_path, params: params
      assert_response :unprocessable_content
      [nil, "   ", "a" * 501, "hidden\u0001code", ["none"]].each do |bad|
        post registration_path, params: params.merge(question_revision: expected, application_answer: bad)
        assert_response :unprocessable_content
        assert_select ".alert", /short answer/
        assert_select "code", count: 0
      end
    end
    post registration_path, params: params.merge(question_revision: expected, application_answer: "a" * 500)
    assert_response :success
    assert_equal 500, RegistrationAnswer.sole.body.length
  end

  test "an old form cannot silently submit an answer to another question or a new policy" do
    get new_registration_path
    data = @credentials.merge(question_revision: revision, application_answer: "An old answer")
    post registration_path, params: data.merge(password_confirmation: "typo")
    assert_response :unprocessable_content
    assert_select "textarea", "An old answer"
    RegistrationSetting.configure!("approval", approval_question: "Which label?")
    assert_no_difference ["Member.count", "RegistrationCount.used", "RegistrationAnswer.count"] do
      post registration_path, params: data
      assert_response :unprocessable_content
      assert_select "label[for=application_answer]", "Which label?"
      assert_not_includes response.body, "An old answer"
      RegistrationSetting.configure!("automatic")
      post registration_path, params: data
      assert_response :unprocessable_content
      assert_select "textarea", count: 0
    end
    post registration_path, params: @credentials.merge(application_answer: "Unasked for")
    assert_redirected_to new_session_path
    assert_empty RegistrationAnswer.all
  end

  test "bad questions keep the saved policy and blank disables the question" do
    sign_in(@owner)
    ["a" * 161, "Two\nlines", ["bad"]].each do |bad|
      patch registration_settings_path, params: { mode: "automatic", daily_limit: 3, approval_question: bad }
      assert_response :unprocessable_content
      assert_select ".alert", /one line/
      assert_select "input[name=daily_limit][value='3']"
      assert_equal @question, RegistrationSetting.approval_question
      assert_equal "approval", Member.registration_mode
      assert_equal 1, RegistrationSetting.daily_limit
    end
    patch registration_settings_path, params: { mode: "approval", approval_question: " " }
    assert_redirected_to registration_settings_path
    visitor = open_session
    visitor.get new_registration_path
    visitor.assert_select "textarea", count: 0
    visitor.post registration_path, params: @credentials
    visitor.assert_redirected_to new_session_path
    assert_empty RegistrationAnswer.all
  end

  test "a Spanish administrator can navigate between registration and invitations" do
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get invitations_path
    assert_select "a[href=?]", registration_settings_path, text: "Revisar los ajustes del registro"
    patch registration_settings_path, params: { mode: "invite" }
    follow_redirect!
    assert_select "a[href=?]", invitations_path, text: "Enviar o revocar una invitación"
    get invitations_path
    assert_select "input[value='Enviar invitación']"
    assert_select "p", "No hay invitaciones pendientes."
  end

  private

  def revision
    css_select("input[name=question_revision]").first["value"]
  end
end
