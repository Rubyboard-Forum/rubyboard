require "test_helper"

class InvitationCodesTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @override = ENV.delete("RUBYBOARD_REGISTRATION")
    @owner = create_member(name: "Host", role: "owner")
    @visitor = open_session
    @credentials = { name: "Wren", password: "a short layover", password_confirmation: "a short layover" }
    RegistrationSetting.configure!("code")
  end

  teardown { ENV["RUBYBOARD_REGISTRATION"] = @override }

  test "an owner can print a batch once and each guest needs a different code" do
    sign_in @owner
    get registration_settings_path
    assert_select "input[name=mode][value=code][checked]"
    assert_select "a[href=?]", invitations_path, text: "Print or revoke invitation codes"
    get invitations_path
    assert_select "form[action=?]", admin_invitation_codes_path
    assert_select "[name=email]", count: 0

    assert_no_emails do
      post admin_invitation_codes_path, params: { count: 3, days: 7 }
      assert_response :success
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_select "[data-print]"
      codes = css_select(".ticket-sheet code").map(&:text)
      assert_equal 3, codes.uniq.length
      code = codes.first
      assert_match(/\A[2-9A-HJ-NP-Z]{5}(-[2-9A-HJ-NP-Z]{5}){3}\z/, code)
      assert_not_includes InvitationCode.all.to_json, code.delete("-")
      assert_nil Invitation.for_token(code)
      get invitations_path
      codes.each { |value| assert_not_includes response.body, value }
      assert_select "form[action^='/admin/invitation_codes/']", count: 3

      @visitor.get new_registration_path
      @visitor.assert_select "[name=invitation_code][required]"
      @visitor.assert_select "[name=email]", count: 0
      @visitor.post registration_path, params: @credentials.merge(invitation_code: code.downcase.tr("-", " "),
        email: "wrong@example.test", verified_at: Time.current, role: "owner", save_recovery_codes: "1")
      @visitor.assert_response :success
      @visitor.assert_select "#recovery-codes li", count: 8
      refute_includes @visitor.response.body, code
      member = Member.find_by!(name: "Wren")
      assert_nil member.email
      assert member.login_allowed?
      refute member.staff?
      assert_equal 2, InvitationCode.count
      assert_no_difference "Member.count" do
        @visitor.post registration_path, params: @credentials.merge(invitation_code: code, name: "Another")
        @visitor.assert_response :unprocessable_content
      end
      assert_equal 1, RegistrationCount.used
    end
  end

  test "approval requires the right code and an answer to the current question" do
    RegistrationSetting.configure!("code_approval", approval_question: "What do you collect?")
    code = issue
    @visitor.get new_registration_path
    @visitor.assert_select "textarea[name=application_answer]"
    @visitor.assert_select "[value='Request account']"
    revision = @visitor.css_select("[name=question_revision]").first["value"]
    params = @credentials.merge(invitation_code: code, question_revision: revision, email_less_status: "active")
    @visitor.post registration_path, params: params
    @visitor.assert_response :unprocessable_content
    refute_includes @visitor.response.body, code
    assert_equal 1, InvitationCode.active.count
    @visitor.post registration_path, params: params.merge(application_answer: "Jazz LPs")
    @visitor.assert_redirected_to new_session_path
    assert_empty InvitationCode.all
    member = Member.pending_registration.sole
    assert_equal "Jazz LPs", RegistrationAnswer.sole.body
    refute member.login_allowed?
    sign_in @owner
    patch approve_registration_settings_path(member)
    assert member.reload.login_allowed?
    assert_empty RegistrationAnswer.all
  end

  test "only an active owner can issue and revoke valid batches" do
    @visitor.post admin_invitation_codes_path, params: { count: 1, days: 7 }
    @visitor.assert_redirected_to new_session_path
    member = create_member
    sign_in member
    post admin_invitation_codes_path, params: { count: 1, days: 7 }
    assert_response :forbidden
    assert_raises(ForumWrite::Forbidden) { InvitationCode.issue!(inviter: member, count: 1, days: 7) }
    assert_empty InvitationCode.all
    code = issue
    url = admin_invitation_code_path(InvitationCode.sole)
    delete url
    assert_response :forbidden
    delete session_path
    sign_in @owner
    delete url
    assert_redirected_to invitations_path
    assert_empty InvitationCode.all
    @visitor.post registration_path, params: @credentials.merge(invitation_code: code)
    @visitor.assert_response :unprocessable_content
    [[0, 7], [21, 7], [1, 0], [1, "7no"], [[1], [1]]].each do |count, days|
      post admin_invitation_codes_path, params: { count: count, days: days }
      assert_redirected_to invitations_path
    end
    assert_empty InvitationCode.all
  end

  test "code is a form credential and survives a rejected name and a full day" do
    code = issue
    RegistrationSetting.configure!("code", daily_limit: 1)
    assert_no_difference "Member.count" do
      @visitor.post registration_path(invitation_code: code), params: @credentials
      @visitor.assert_response :unprocessable_content
      @visitor.post registration_path, params: @credentials.merge(invitation_code: [code])
      @visitor.assert_response :unprocessable_content
      @visitor.post registration_path, params: @credentials.merge(invitation_code: code, name: @owner.name)
      @visitor.assert_response :unprocessable_content
      assert_equal 0, RegistrationCount.used
      RegistrationCount.create!(day: Time.now.utc.to_date, registrations: 1)
      @visitor.post registration_path, params: @credentials.merge(invitation_code: code)
      @visitor.assert_response :unprocessable_content
      assert_equal 1, InvitationCode.active.count
    end
    travel 1.day do
      @visitor.post registration_path, params: @credentials.merge(invitation_code: code)
      @visitor.assert_redirected_to new_session_path
      assert_equal 1, RegistrationCount.used
    end
  end

  test "expired tickets and tickets issued by suspended owners cannot be redeemed" do
    code = issue
    assert_no_difference "Member.count" do
      travel 8.days do
        @visitor.post registration_path, params: @credentials.merge(invitation_code: code)
        @visitor.assert_response :unprocessable_content
      end
      @owner.update!(suspended_at: Time.current)
      @visitor.post registration_path, params: @credentials.merge(invitation_code: code)
      @visitor.assert_response :unprocessable_content
    end
  end

  test "changing registration modes invalidates old tickets and mail links" do
    code = issue
    RegistrationSetting.configure!("invite")
    assert_empty InvitationCode.all
    _, link = Invitation.issue!("reader@example.test", inviter: @owner)
    RegistrationSetting.configure!("code")
    assert_empty Invitation.all
    assert_no_difference "Member.count" do
      @visitor.post registration_path, params: @credentials.merge(token: link)
      @visitor.assert_redirected_to new_registration_path
      @visitor.post registration_path, params: @credentials.merge(invitation_code: code)
      @visitor.assert_response :unprocessable_content
      @visitor.post registration_path, params: @credentials
      @visitor.assert_response :unprocessable_content
    end
  end

  test "the invitation flow works in Spanish" do
    @owner.update!(locale: "es-ES")
    sign_in @owner
    get invitations_path
    assert_select "h1", "Códigos de invitación"
    @visitor.get new_registration_path(language: "es-ES")
    @visitor.assert_select "label[for=invitation_code]", "Código de invitación"
    @visitor.get faq_path
    assert_includes @visitor.response.body, "código de invitación de un solo uso"
  end

  private

  def issue
    InvitationCode.issue!(inviter: @owner, count: 1, days: 7).first.last
  end
end
