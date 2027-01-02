require "test_helper"

class AccountMailRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    @now = Time.utc(2035, 6, 12, 12)
    travel_to @now
    @mail_limit = ENV.delete("RUBYBOARD_MAIL_LIMIT")
    @addresses = 4.times.map { "parallel-#{SecureRandom.hex(8)}@example.test" }
  end

  teardown do
    Invitation.where(email: @addresses).delete_all
    AccountMailAttempt.where(attempted_at: @now).delete_all
    ENV["RUBYBOARD_MAIL_LIMIT"] = @mail_limit
  end

  test "simultaneous signup requests send one usable link" do
    responses = race do
      browser = open_session
      browser.post verification_path, params: { email: @addresses.first }
      browser.response
    end
    assert responses.all? { |response| response.status == 303 && response.location == new_verification_url }
    assert_equal 1, AccountMailAttempt.count
    message = ActionMailer::Base.deliveries.sole
    url = message.body.decoded.lines.map(&:strip).find { |line| line.start_with?("http") }
    token = Rack::Utils.parse_query(URI(url).query).fetch("token")
    assert_equal @addresses.first, Invitation.for_token(token).email
  end

  test "one remaining board delivery cannot be claimed by two workers" do
    29.times do |index|
      AccountMailAttempt.reserve!(email: "visitor#{index}@example.test", source: "192.0.2.#{index + 1}")
    end
    results = race do |index|
      AccountMailer.send_invitation(@addresses.fetch(index), remote_ip: "192.0.2.#{index + 80}")
    rescue AccountMailAttempt::Blocked
      false
    end
    assert_equal 1, results.count(true)
    assert_equal 30, AccountMailAttempt.count
    assert_equal ActionMailer::Base.deliveries.sole.to, Invitation.where(email: @addresses).pluck(:email)
  end

  private

  def race
    ready = Queue.new
    start = Queue.new
    workers = 2.times.map do |index|
      Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          ready << true
          start.pop
          yield index
        end
      end
    end
    workers.size.times { ready.pop }
    workers.size.times { start << true }
    workers.map(&:value)
  end
end
