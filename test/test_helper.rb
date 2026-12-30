ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"

class ActiveSupport::TestCase
  setup do
    Rails.cache.clear
    ActionMailer::Base.deliveries.clear
  end

  def create_member(name: "reader", email: "#{name}@example.test", password: "correct horse battery staple", **attrs)
    Member.create!({ name: name, email: email, password: password, verified_at: Time.current }.merge(attrs))
  end

  def assert_database_error(error, &block)
    assert_raises(error) { ApplicationRecord.transaction(requires_new: true, &block) }
  end
end

class ActionDispatch::IntegrationTest
  def sign_in(member, password: "correct horse battery staple")
    post session_path, params: { email: member.email, password: password }
    return unless member.staff? && response.redirect? && response.location == new_two_factor_url
    follow_redirect!
    key = member.reload.otp_secret || css_select("#setup-key").first.text
    post two_factor_path, params: { otp_code: ROTP::TOTP.new(key).now }
  end
end
