class AccountMailer < ActionMailer::Base
  before_deliver do
    # Direct calls from board tasks still count against recipient and board limits.
    permit = params.fetch(:permit) { AccountMailAttempt.reserve!(email: message.destinations.sole, source: :board) }
    permit.use!(message.destinations)
  end
  default from: -> { ENV.fetch("RUBYBOARD_MAIL_FROM", "RubyBoard <board@example.test>") }

  def self.send_invitation(email, remote_ip:, inviter: nil)
    return false unless perform_deliveries
    Invitation.new(email: email).validate!
    invitation, message = AccountMailAttempt.reserve!(email: email, source: remote_ip, sender: inviter) do |permit|
      invite, token = Invitation.issue!(email, inviter: inviter)
      [invite, with(permit: permit).registration(invite, token)]
    end
    sent = deliver(message)
    invitation.destroy! if !sent && inviter
    sent
  end

  def self.send_recovery(member, remote_ip:)
    return false unless perform_deliveries && member
    email = member.email
    message = AccountMailAttempt.reserve!(email: email, source: remote_ip) do |permit|
      token = member.issue_recovery_token!
      raise AccountMailAttempt::Blocked unless token && member.email == email
      with(permit: permit).recovery(member, token)
    end
    deliver(message)
  end

  def self.deliver(message)
    return false unless perform_deliveries

    message.deliver_now
    true
  rescue StandardError => error
    Rails.logger.error("Account email delivery failed (#{error.class})")
    false
  end

  def registration(invitation, token)
    @invite = invitation.inviter_id.present?
    @board_name = BoardSetting.current.name
    @link = new_registration_url(token: token, language: (I18n.locale.to_s unless I18n.locale == :en))
    mail to: invitation.email, subject: I18n.t(@invite ? "account_flow.mail.invitation_subject" : "account_flow.mail.verification_subject", board: @board_name)
  end

  def recovery(member, token)
    I18n.with_locale(member.locale) do
      @board_name = BoardSetting.current.name
      @link = edit_password_url(token: token, language: (I18n.locale.to_s unless I18n.locale == :en))
      mail to: member.email, subject: I18n.t("account_flow.mail.recovery_subject", board: @board_name)
    end
  end
end
