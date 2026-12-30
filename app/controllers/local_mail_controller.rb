# The local mail sandbox has no external transport or persistent mailbox.
class LocalMailController < ApplicationController
  def index
    return head :not_found unless Rails.env.development? && request.local?
    @messages = ActionMailer::Base.deliveries.last(20).reverse.filter_map do |message|
      url = message.body.decoded.lines.map(&:strip).find { |line| line.start_with?("http://127.0.0.1:") }
      next unless url
      uri = URI.parse(url)
      next unless [new_registration_path, edit_password_path, alerts_path].include?(uri.path)
      { email: message.to.first, subject: message.subject, path: uri.request_uri }
    end
  end
end
