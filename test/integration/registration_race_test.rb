require "test_helper"

class RegistrationRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    travel_to Time.utc(2032, 1, 25, 12)
    @emails = 2.times.map { "double-#{SecureRandom.hex(6)}@example.test" }
  end

  teardown do
    Member.where(email: @emails).delete_all
    Invitation.where(email: @emails).delete_all
    RegistrationCount.where(day: Date.new(2032, 1, 25)).delete_all
  end

  test "submitting one invitation from two browsers creates just one account" do
    _, token = Invitation.issue!(@emails.first)
    responses = race([token, token])
    assert_equal 1, Member.where(email: @emails.first).count
    assert_not Invitation.exists?(email: @emails.first)
    assert_equal 1, responses.count { |response| response.location == new_session_url }
    assert responses.all? { |response| response.status.in?([303, 422]) }
    assert_equal 1, RegistrationCount.used
  end

  test "two invitations racing for the final slot leave one valid unused invitation" do
    RegistrationSetting.configure!("open", daily_limit: 1)
    tokens = @emails.map { |email| Invitation.issue!(email).last }
    responses = race(tokens)
    assert_equal [303, 422], responses.map(&:status).sort
    winner = Member.where(email: @emails).sole
    assert_equal 1, RegistrationCount.used
    assert_equal @emails - [winner.email], tokens.filter_map { |token| Invitation.for_token(token)&.email }
  ensure
    RegistrationSetting.delete_all
  end

  private

  def race(tokens)
    ready = Queue.new
    start = Queue.new
    browsers = tokens.each_with_index.map do |token, index|
      Thread.new do
        browser = open_session
        ready.push(true)
        start.pop
        browser.post registration_path, params: { token: token, name: "Racing#{index}",
          password: "example password", password_confirmation: "example password" }
        browser.response
      end
    end
    2.times { ready.pop }
    2.times { start.push(true) }
    browsers.map(&:value)
  end
end
