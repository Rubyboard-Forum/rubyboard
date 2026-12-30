class AlertMailer < ActionMailer::Base
  before_deliver { MailBudget.reserve!(message.destinations.length) }
  default from: -> { ENV.fetch("RUBYBOARD_MAIL_FROM", "RubyBoard <board@example.test>") }

  def summary(preference, counts)
    @mentions = counts.fetch("mention", 0)
    @replies = counts.fetch("reply", 0)
    @new_topics = counts.fetch("new_topic", 0)
    @board_name = BoardSetting.current.name
    @unsubscribe = unsubscribe_notification_mail_url(token: preference.generate_token_for(:unsubscribe))
    title = preference.frequency == "daily" ? "Daily digest" : "New alerts"
    # Stable across transport retries. Never put a member ID or address in the ID.
    key = Digest::SHA256.hexdigest([preference.nonce, preference.batch_end].join(":"))
    mail to: preference.member.email, subject: "#{title} · #{@board_name}",
      message_id: "<#{key}@#{default_url_options.fetch(:host)}>"
  end
end
