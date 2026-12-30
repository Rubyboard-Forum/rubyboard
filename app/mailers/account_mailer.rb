class AccountMailer < ActionMailer::Base
  before_deliver { MailBudget.reserve!(message.destinations.length, account: true) }
  default from: -> { ENV.fetch("RUBYBOARD_MAIL_FROM", "RubyBoard <board@example.test>") }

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
