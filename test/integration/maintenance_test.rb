require "test_helper"

class MaintenanceTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner", time_zone: "Madrid")
    @writer = create_member(name: "Reader")
    @start = Time.utc(2027, 3, 28, 2, 15)
    @finish = @start + 30.minutes
  end

  test "an owner enters UTC even during a missing local hour, and clearing both fields cancels" do
    travel_to @start
    sign_in(@owner)
    window = { maintenance_starts_at: "2027-03-28T02:15", maintenance_ends_at: "2027-03-28T02:45" }
    save(window)
    assert_redirected_to admin_board_settings_path
    settings = BoardSetting.sole
    assert_equal @start, settings.maintenance_starts_at
    assert_equal @finish, settings.maintenance_ends_at
    assert_equal @finish, settings.maintenance_until
    assert settings.read_only?
    refute settings.read_only
    follow_redirect!
    assert_response :success
    assert_select "#board_setting_read_only[checked]", count: 0
    window.each do |name, value|
      assert_select "input[type=datetime-local][id=?][value=?]", "board_setting_#{name}", value
    end

    revision = settings.revision
    save(tagline: "Paused")
    assert_equal @finish, BoardSetting.current.maintenance_until
    patch admin_board_settings_path, params: { revision: revision,
      board_setting: { maintenance_starts_at: "", maintenance_ends_at: "" } }
    assert_response :conflict
    assert_equal @finish, BoardSetting.current.maintenance_until
    save(maintenance_starts_at: "", maintenance_ends_at: "")
    assert_redirected_to admin_board_settings_path
    refute settings.reload.read_only?
    assert_nil settings.maintenance_starts_at
    assert_nil settings.maintenance_ends_at
  end

  test "one cached object crosses both boundaries and emergency mode always wins" do
    settings = BoardSetting.current
    settings.update!(maintenance_starts_at: @start, maintenance_ends_at: @finish)
    revision = settings.revision
    travel_to @start - 1.second
    refute settings.read_only?
    assert_nil settings.maintenance_until
    travel_to @start
    assert settings.read_only?
    assert_equal @finish, settings.maintenance_until
    assert settings.maintenance_until.utc?
    assert_raises(PostingPolicy::Blocked) { PostingPolicy.check_open!(settings) }
    travel_to @finish - 1.second
    assert settings.read_only?
    travel_to @finish
    refute settings.read_only?
    assert_nil settings.maintenance_until
    assert_equal revision, settings.reload.revision

    travel_to @start
    settings.update!(read_only: true)
    assert settings.read_only?
    assert_nil settings.maintenance_until
    get root_path
    assert_select ".notice", text: /The board is read only/
    assert_not_includes response.body, "Posting resumes"
    travel_to @finish
    assert settings.read_only?
    assert_nil settings.maintenance_until
    settings.update!(read_only: false)
    refute settings.read_only?
    travel_to @start
    assert settings.read_only?
    assert_equal @finish, settings.maintenance_until
  end

  test "incomplete, inverted and invalid windows reject the whole save" do
    sign_in(@owner)
    save(name: "Keep it")
    fields = { name: "Lost change", maintenance_starts_at: "2027-03-28T02:15", maintenance_ends_at: "2027-03-28T02:45" }
    ["", "invalid", "2027-03-28T02:45", "2027-03-28T03:00", "2027-02-29T02:00", "2027-03-27T24:00",
      "2027-03-27T01:00+02:00", "0000-01-01T10:15", ["2027-03-28T02:15"]].each do |bad|
      save(fields.merge(maintenance_starts_at: bad))
      assert_response :unprocessable_content
      assert_select ".board-settings [role=alert]"
      assert_nil BoardSetting.current.maintenance_starts_at
      assert_equal "Keep it", BoardSetting.current.name
    end
    save(fields.merge(maintenance_ends_at: ""))
    assert_response :unprocessable_content
    assert_nil BoardSetting.current.maintenance_ends_at
    assert_database_error(ActiveRecord::StatementInvalid) { BoardSetting.update_all(maintenance_starts_at: @start) }
    assert_database_error(ActiveRecord::StatementInvalid) do
      BoardSetting.update_all(maintenance_starts_at: @finish, maintenance_ends_at: @start)
    end
  end

  test "the schedule pauses existing forms, allows drafts and expires without a job" do
    travel_to @start - 1.minute
    forum = Category.create!(name: "Club").forums.create!(name: "Walks")
    topic = forum.start_topic(@owner, "Weather", "Fine today")
    reply = topic.posts.create!(member: @writer, body: "Cloudy")
    poll = Poll.create!(topic: topic, member: @owner, question: "When?", options: %w[Early Late])
    settings = BoardSetting.current
    settings.update!(maintenance_starts_at: @start, maintenance_ends_at: @finish)
    sign_in(@writer)
    get topic_path(topic)
    assert_select "#composer"
    assert_select ".notice", text: /The board is read only/, count: 0
    travel_to @start
    get topic_path(topic)
    assert_select ".notice time", text: "Mar 28, 2027 at 02:45 UTC"
    assert_select ".post-photo-add", count: 0
    data = { body: "Bring an umbrella", submission_key: SecureRandom.uuid }
    assert_no_difference ["Post.count", "PrivateMessage.count", "PollVote.count", "PostRevision.count"] do
      post topic_posts_path(topic), params: data
      assert_response :unprocessable_content
      patch post_path(reply), params: { revision_number: 0, body: "Rain" }
      assert_response :unprocessable_content
      delete post_path(reply), params: { revision_number: 0 }
      assert_response :unprocessable_content
      post poll_votes_path(topic), params: { choice: 1 }
      assert_response :unprocessable_content
      assert_raises(PostingPolicy::Blocked) do
        PrivateMessage.deliver!(@writer, @owner.id, body: "Message", key: SecureRandom.hex(16))
      end
      guest = open_session
      guest.post registration_path, params: { name: "Another" }
      guest.assert_response :unprocessable_content
      post topic_posts_path(topic), params: data.merge(intent: "save")
      assert_equal data.fetch(:body), Draft.sole.body
    end
    travel_to @finish
    get topic_path(topic)
    assert_select ".notice", text: /The board is read only/, count: 0
    assert_difference "Post.count", 1 do
      post topic_posts_path(topic), params: data.merge(draft_version: Draft.sole.version)
    end
    assert_response :see_other
    assert_equal data.fetch(:body), Post.last.body
  end

  test "members cannot set the window and settings with legacy columns still respect the manual switch" do
    sign_in(@writer)
    save(maintenance_starts_at: "2027-03-28T02:15", maintenance_ends_at: "2027-03-28T02:45")
    assert_response :forbidden
    assert_empty BoardSetting.all
    BoardSetting.current.update!(read_only: true)
    previous = BoardSetting.select(:id, :read_only).sole
    assert previous.read_only?
    previous.read_only = false
    refute previous.read_only?
    assert_nil previous.maintenance_until
  end

  private

  def save(fields)
    patch admin_board_settings_path, params: { revision: BoardSetting.current.revision, board_setting: fields }
  end
end
