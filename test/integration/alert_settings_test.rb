require "test_helper"

class AlertSettingsTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Maple")
    @reader = create_member(name: "River")
    @forum = Category.create!(name: "Club").forums.create!(name: "Planning")
    @topic = @forum.start_topic(@author, "Picnic", "Pick a place")
  end

  test "only the active member can change their alerts and settings survive sign out" do
    get alert_settings_path
    assert_redirected_to new_session_path
    patch alert_settings_path, params: { member: off }
    assert_redirected_to new_session_path
    sign_in(@reader)
    get alerts_path
    assert_select "a[href=?]", alert_settings_path, text: "Alert settings"
    get alert_settings_path
    assert_response :ok
    assert_select "input[type=checkbox][checked]", 3
    patch alert_settings_path, params: { member: off.merge(id: @author.id, role: "owner"), frequency: "hourly" }
    assert_redirected_to alerts_path
    follow_redirect!
    assert_select "p", /All new alerts are switched off/
    assert_equal [false], @reader.reload.alert_choices.values.uniq
    assert_equal [true], @author.reload.alert_choices.values.uniq
    assert_not @reader.staff?
    assert_empty AlertMail.all
    delete session_path
    sign_in(@reader)
    get alert_settings_path
    assert_select "input[type=checkbox]", 3
    assert_select "input[type=checkbox][checked]", 0
  end

  test "a missing or malformed checkbox never changes a setting" do
    sign_in(@reader)
    [off.except(:alert_on_reply), off.merge(alert_on_reply: "maybe"), off.merge(alert_on_reply: ["0"])].each do |fields|
      patch alert_settings_path, params: { member: fields }
      assert_response :bad_request
      assert_equal [true], @reader.reload.alert_choices.values.uniq
    end
  end

  test "email-less members have the same choices without an email prompt" do
    @reader.update!(email: nil, verified_at: nil, email_less_status: "active", locale: "es-ES")
    post session_path, params: { email: @reader.name, password: "correct horse battery staple" }
    get alert_settings_path
    assert_select "h1", "Configurar avisos"
    assert_select "a[href=?]", notification_mail_path, count: 0
    patch alert_settings_path, params: { member: off.merge(alert_on_mention: "1") }
    assert_redirected_to alerts_path
    assert_equal({ "mention" => true, "reply" => false, "new_topic" => false }, @reader.reload.alert_choices)
    assert_empty AlertMail.all
  end

  test "disabled mentions cannot create an unrelated reply and a watch remains independent" do
    @reader.update!(alert_on_mention: false)
    @topic.posts.create!(member: @author, body: "Hi @River")
    assert_empty Alert.all
    TopicFollow.create!(member: @reader, topic: @topic, kind: "subscription")
    @topic.posts.create!(member: @author, body: "Can you come, @River?")
    assert_equal "reply", Alert.sole.reason
    ForumWatch.create!(member: @reader, forum: @forum)
    @forum.start_topic(@author, "Lunch", "Hi @River")
    assert_equal %w[reply new_topic], Alert.order(:id).pluck(:reason)
    @reader.update!(alert_on_reply: false, alert_on_new_topic: false)
    assert_no_difference "Alert.count" do
      @topic.posts.create!(member: @author, body: "Any news?")
      @forum.start_topic(@author, "Dinner", "Bring a plate")
    end
    @reader.update!(alert_on_mention: true)
    @topic.posts.create!(member: @author, body: "Thanks @River")
    assert_equal "mention", Alert.last.reason
    assert_equal 1, TopicFollow.count
    assert_equal 1, ForumWatch.count
  end

  test "pending email skips disabled types without losing the alert or changing mail frequency" do
    AlertMail.configure(@reader, "daily")
    @topic.posts.create!(member: @author, body: "Hi @River")
    @reader.update!(alert_on_mention: false)
    travel 25.hours
    assert_equal 1, AlertDispatch.run[:skipped]
    assert_empty ActionMailer::Base.deliveries
    assert_equal 1, Alert.unread.count
    assert_equal "daily", AlertMail.sole.frequency
    @reader.update!(alert_on_mention: true)
    travel 26.hours
    assert_empty AlertDispatch.run
    assert_empty ActionMailer::Base.deliveries
  end

  private

  def off
    { alert_on_mention: "0", alert_on_reply: "0", alert_on_new_topic: "0" }
  end
end
