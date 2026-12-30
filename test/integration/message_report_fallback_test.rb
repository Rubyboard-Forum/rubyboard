require "test_helper"

class MessageReportFallbackTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "River")
    @message = PrivateMessage.deliver!(@owner, @reader.id, body: "Sole owner message", key: SecureRandom.hex(16))
    BoardSetting.current.update!(abuse_contact_email: "safety@example.test")
    sign_in(@reader)
  end

  test "report against sole owner provides an independent contact without forwarding anything" do
    get new_message_report_path(message_id: @message.id)
    assert_response :success
    assert_includes response.body, "independent owner is currently unavailable"
    assert_select "a[href=?]", "mailto:safety@example.test"
    assert_select "input[value='Send report']", count: 0
    assert_no_difference "MessageReport.count" do
      post message_reports_path, params: { message_id: @message.id, category: "harassment" }
      assert_response :unprocessable_content
      assert_select "a[href=?]", "mailto:safety@example.test"
    end
    assert_empty ActionMailer::Base.deliveries
  end

  test "an absent reviewer and approaching expiry are visible only to the reporter and eligible staff" do
    reviewer = create_member(name: "SecondHost", role: "owner")
    report = MessageReport.submit!(@reader, @message.id, "harassment")
    reviewer.update!(suspended_at: Time.current)
    travel 84.days
    sign_in(@reader)
    get conversations_path
    assert_includes response.body, "1 open message report expiring"
    get mine_message_reports_path
    assert_response :success
    assert_includes response.body, "expires within seven days"
    assert_includes response.body, "No independent reviewer"
    assert_select "a[href=?]", "mailto:safety@example.test"
    assert_not_includes response.body, @message.body
    accused = open_session
    accused.sign_in(@owner)
    accused.get mine_message_reports_path
    accused.assert_not_includes accused.response.body, "Report ##{report.id}"
    accused.get message_report_path(report)
    accused.assert_response :not_found
    reviewer.update!(suspended_at: nil)
    staff = open_session
    staff.sign_in(reviewer)
    staff.get message_reports_path
    staff.assert_includes staff.response.body, "Review before expiry"
    travel 7.days
    get mine_message_reports_path
    assert_not_includes response.body, "Report ##{report.id}"
    assert_empty ActionMailer::Base.deliveries
  end
end
