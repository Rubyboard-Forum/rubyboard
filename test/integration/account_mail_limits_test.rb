require "test_helper"

class AccountMailLimitsTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @address = "robin@example.test"
    @limit = ENV.delete("RUBYBOARD_MAIL_LIMIT")
    RegistrationSetting.configure!("open")
    travel_to Time.utc(2031, 2, 10, 12)
  end

  teardown do
    ENV["RUBYBOARD_MAIL_LIMIT"] = @limit
  end

  test "a double click preserves the first registration link and its exact recipient" do
    assert_emails(1) { post verification_path, params: { email: "Robin+Forum@example.test" } }
    assert_equal ["robin+forum@example.test"], ActionMailer::Base.deliveries.sole.to
    digest = Invitation.sole.token_digest
    assert_no_emails do
      ["robin+forum@example.test", "ROBIN+NEW@example.test", @address].each do |email|
        Rails.cache.clear
        post verification_path, params: { email: email }
        assert_redirected_to new_verification_path
        assert_equal digest, Invitation.sole.token_digest
      end
    end
    assert_equal 1, AccountMailAttempt.count
    travel 60.seconds
    assert_emails(1) { post verification_path, params: { email: "robin+forum@example.test" } }
    refute_equal digest, Invitation.sole.token_digest
  end

  test "a blocked reset looks like any other reset and does not replace a usable token" do
    member = create_member(email: @address)
    assert_emails(1) { post password_path, params: { email: @address } }
    previous = member.reload.reset_nonce
    notice = flash[:notice]
    assert_no_emails do
      [@address.upcase, "unknown@example.test", "robin+tag@example.test"].each do |address|
        post password_path, params: { email: address }
        assert_redirected_to new_password_path
        assert_equal notice, flash[:notice]
      end
    end
    assert_equal previous, member.reload.reset_nonce
    assert_equal 1, AccountMailAttempt.count
  end

  test "invitations, registration and recovery all charge one mailbox" do
    sign_in(create_member(name: "Host", role: "owner"))
    assert_emails(1) { post invitations_path, params: { email: @address } }
    first = Invitation.sole.token_digest
    assert_no_emails do
      post invitations_path, params: { email: @address }
      assert_redirected_to invitations_path
      assert_equal I18n.t("invite_desk.limited"), flash[:alert]
      assert_equal first, Invitation.sole.token_digest
      delete session_path
      post verification_path, params: { email: "robin+signup@example.test" }
      assert_redirected_to new_verification_path
      member = create_member(name: "Reader", email: "robin+recovery@example.test")
      post password_path, params: { email: member.email }
      assert_redirected_to new_password_path
      assert_nil member.reload.reset_nonce
    end
  end

  test "a full monthly budget prevents token rotation and charges no extra attempt" do
    ENV["RUBYBOARD_MAIL_LIMIT"] = "2"
    reader = create_member(email: @address)
    post password_path, params: { email: reader.email }
    post verification_path, params: { email: "second@example.test" }
    old_nonce = reader.reload.reset_nonce
    old_invite = Invitation.sole.token_digest
    travel 90.seconds
    assert_no_emails do
      post password_path, params: { email: reader.email }
      assert_redirected_to new_password_path
      post verification_path, params: { email: "second@example.test" }
      assert_redirected_to new_verification_path
    end
    assert_equal 2, MailBudget.used
    assert_equal 2, AccountMailAttempt.count
    assert_equal old_nonce, reader.reload.reset_nonce
    assert_equal old_invite, Invitation.sole.token_digest
  end

  test "storage failure leaves no message and no pending link" do
    original = AccountMailAttempt.table_name
    AccountMailAttempt.table_name = "missing_account_mail_attempts"
    assert_no_emails do
      post verification_path, params: { email: @address }
      assert_redirected_to new_verification_path
    end
    assert_empty Invitation.all
  ensure
    AccountMailAttempt.table_name = original
    AccountMailAttempt.reset_column_information
  end

  test "invalidating the underlying action rolls back both budgets" do
    ENV["RUBYBOARD_MAIL_LIMIT"] = "1"
    RegistrationSetting.configure!("closed")
    assert_raises(Invitation::RegistrationDisabled) do
      AccountMailer.send_invitation(@address, remote_ip: "192.0.2.1")
    end
    assert_equal 0, MailBudget.used
    assert_empty AccountMailAttempt.all
    assert_empty ActionMailer::Base.deliveries
  end
end
