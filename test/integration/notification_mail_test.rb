require "test_helper"

class NotificationMailTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Maple")
    @reader = create_member(name: "River")
    @forum = Category.create!(name: "Club").forums.create!(name: "Planning")
    @topic = @forum.start_topic(@author, "Secret plans", "What next?")
  end

  test "opt in only for verified members, tied to the current account and no historical backfill" do
    mention
    assert_empty AlertDispatch.run
    get notification_mail_path
    assert_redirected_to new_session_path
    sign_in(@reader)
    get alerts_path
    assert_select "a[href=?]", notification_mail_path
    get notification_mail_path
    assert_select "option[selected][value=off]"
    patch notification_mail_path, params: { frequency: "always" }
    assert_response :unprocessable_content
    assert_empty AlertMail.all
    patch notification_mail_path, params: { frequency: "hourly", member_id: @author.id }
    assert_redirected_to alerts_path
    assert_equal @reader, AlertMail.sole.member
    travel 2.hours
    assert_empty AlertDispatch.run
    assert_empty ActionMailer::Base.deliveries

    guest = create_member(name: "Blue", email: nil, verified_at: nil, email_less_status: "active")
    other = open_session
    other.post session_path, params: { email: guest.name, password: "correct horse battery staple" }
    other.get alerts_path
    other.assert_select "a[href=?]", notification_mail_path, count: 0
    other.patch notification_mail_path, params: { frequency: "daily" }
    other.assert_response :forbidden
  end

  test "daily digest counts each new unread visible post once and reveals no post details" do
    AlertMail.configure(@reader, "daily")
    follow
    mention
    @topic.posts.create!(member: @author, body: "Second private note")
    Alert.publish(@topic.posts.last)
    mention
    Alert.last.update!(read_at: Time.current)
    travel 23.hours
    assert_empty AlertDispatch.run
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:sent]
    assert_empty AlertDispatch.run
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [@reader.email], mail.to
    assert_match(/Daily digest/, mail.subject)
    assert_includes mail.body.decoded, "1 mention"
    assert_includes mail.body.decoded, "1 reply"
    assert_includes mail.body.decoded, alerts_path
    assert_no_match(/Secret plans|private note|Maple|River|Planning/, mail.body.decoded)
    assert_equal 2, Alert.unread.count
    travel 26.hours
    assert_empty AlertDispatch.run
  end

  test "unsubscribe needs confirmation, cannot be forged and expires on reactivation" do
    AlertMail.configure(@reader, "hourly")
    mention
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:sent]
    link = URI.parse(ActionMailer::Base.deliveries.sole.body.decoded.lines.last.strip)
    get link.request_uri
    assert_response :success
    token = css_select("input[name=token]").first["value"]
    post stop_notification_mail_path, params: { token: token + "x" }
    assert_response :not_found
    assert_equal "hourly", AlertMail.sole.frequency
    post stop_notification_mail_path, params: { token: token }
    assert_redirected_to root_path
    assert_equal "off", AlertMail.sole.frequency
    assert_equal 1, Alert.unread.count
    AlertMail.configure(@reader, "daily")
    post stop_notification_mail_path, params: { token: token }
    assert_response :not_found
    assert_equal "daily", AlertMail.sole.frequency
  end

  test "a move out of sight, a suspension, changed address or unsubscribed topic cancels delivery" do
    AlertMail.configure(@reader, "hourly")
    follow
    @topic.posts.create!(member: @author, body: "First note")
    TopicFollow.delete_all
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:skipped]
    mention
    @forum.update!(access_mode: "staff")
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:skipped]
    @forum.update!(access_mode: "public")
    mention
    @reader.update!(suspended_at: Time.current)
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:skipped]
    @reader.update!(suspended_at: nil)
    mention
    @reader.update!(email: "elsewhere@example.test")
    travel 2.hours
    assert_equal 1, AlertDispatch.run[:skipped]
    assert_empty ActionMailer::Base.deliveries
  end

  test "failed delivery retries only its reserved batch, then rechecks access" do
    AlertMail.configure(@reader, "hourly")
    first = mention
    travel 2.hours
    outage { assert_equal 1, AlertDispatch.run[:retry] }
    assert_empty AlertDispatch.run
    mention
    first.destroy!
    travel 6.minutes
    assert_equal 1, AlertDispatch.run[:skipped]
    assert_empty ActionMailer::Base.deliveries
    travel 1.hour
    assert_equal 1, AlertDispatch.run[:sent]
    assert_equal 1, ActionMailer::Base.deliveries.count
    assert_equal Alert.last.id, AlertMail.sole.through_id
  end

  test "an abandoned lease recovers and exhausts a bounded retry budget" do
    AlertMail.configure(@reader, "hourly")
    mention
    travel 2.hours
    AlertMail.sole.update!(lease: "stale", due_at: 5.minutes.from_now, batch_end: Alert.sole.id)
    assert_empty AlertDispatch.run
    outage do
      travel 6.minutes
      AlertDispatch::BACKOFF.each do |delay|
        assert_equal 1, AlertDispatch.run[:retry]
        travel delay + 1.minute
      end
      assert_equal 1, AlertDispatch.run[:discarded]
    end
    travel 1.day
    assert_empty AlertDispatch.run
    mention
    assert_equal 1, AlertDispatch.run[:sent]
    assert_includes ActionMailer::Base.deliveries.sole.body.decoded, "1 mention"
  end

  test "a hard bounce suppresses delivery until the operator clears it and member opts back in" do
    AlertMail.configure(@reader, "hourly")
    mention
    AlertMail.suppress!(@reader.email)
    travel 2.hours
    assert_empty AlertDispatch.run
    assert_not AlertMail.configure(@reader, "hourly")
    AlertMail.suppress!(@reader.email, bounced: false)
    assert_equal "off", AlertMail.sole.frequency
    AlertMail.configure(@reader, "hourly")
    travel 2.hours
    assert_empty AlertDispatch.run
  end

  test "disabled mail leaves due deliveries and existing recovery tokens untouched" do
    AlertMail.configure(@reader, "hourly")
    mention
    travel 2.hours
    recovery = @reader.issue_recovery_token!
    previous = ActionMailer::Base.perform_deliveries
    begin
      ActionMailer::Base.perform_deliveries = false
      assert_empty AlertDispatch.run
      assert_not AccountMailer.deliver(AccountMailer.recovery(@reader, "ignored"))
      get new_session_path
      assert_select "a[href=?]", new_password_path, 0
      get new_password_path
      assert_redirected_to new_session_path
      post password_path, params: { email: @reader.email }
      assert_redirected_to new_session_path
      assert_equal @reader, Member.recovery_for(recovery)
      assert_empty ActionMailer::Base.deliveries
    ensure
      ActionMailer::Base.perform_deliveries = previous
    end
    assert_equal 1, AlertDispatch.run[:sent]
  end

  private

  def mention
    @topic.posts.create!(member: @author, body: "A private note @River")
  end

  def follow
    TopicFollow.create!(member: @reader, topic: @topic, kind: "subscription")
  end

  def outage
    original = AlertMailer.delivery_method
    AlertMailer.delivery_method = :unavailable
    yield
  ensure
    AlertMailer.delivery_method = original
  end
end
