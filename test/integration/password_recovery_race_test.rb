require "test_helper"

class PasswordRecoveryRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  test "simultaneous resets can consume a password recovery code only once" do
    member = create_member(name: "Recover#{SecureRandom.hex(5)}")
    code = member.issue_password_recovery_codes!.first
    ready = Queue.new
    start = Queue.new
    attempts = 2.times.map do |index|
      Thread.new do
        browser = open_session
        ready.push(true)
        start.pop
        password = "fresh replacement #{index}"
        browser.post password_recovery_path, params: { member_name: member.name, password_recovery_code: code,
          password: password, password_confirmation: password }
        [password, browser.response.status]
      end
    end
    2.times { ready.pop }
    2.times { start.push(true) }
    results = attempts.map(&:value)
    assert_equal [303, 422], results.map(&:last).sort
    assert member.reload.matches_password?(results.find { |_, status| status == 303 }.first)
    assert_equal 7, member.password_recovery_digests.length
  ensure
    member&.destroy!
  end
end
