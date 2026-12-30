require "test_helper"

class SlowModesTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member(name: "Aster")
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "Talk", slow_mode_seconds: 60)
    @topic = @forum.start_topic(@owner, "The allotment", "What grows here?")
    @data = { submission_key: SecureRandom.uuid, body: "A private basil note" }
  end

  test "owners can set a bounded interval and stale forms never overwrite a change" do
    sign_in(@owner)
    get edit_admin_slow_mode_path(@forum)
    assert_response :success
    assert_select "input[name=previous][value='60']"
    ["-1", "86401", "30.5", "x", ""].each do |seconds|
      patch admin_slow_mode_path(@forum), params: { previous: "60", slow_mode_seconds: seconds }
      assert_response :unprocessable_content
      assert_equal 60, @forum.reload.slow_mode_seconds
    end
    patch admin_slow_mode_path(@forum), params: { previous: "60", slow_mode_seconds: "86400" }
    assert_redirected_to edit_admin_slow_mode_path(@forum)
    patch admin_slow_mode_path(@forum), params: { previous: "60", slow_mode_seconds: "1" }
    assert_response :conflict
    assert_equal 86_400, @forum.reload.slow_mode_seconds
    patch admin_slow_mode_path(@forum), params: { previous: "86400", slow_mode_seconds: "0" }
    assert_response :see_other
    assert_equal 0, @forum.reload.slow_mode_seconds
    visitor = open_session
    visitor.sign_in(@member)
    visitor.get edit_admin_slow_mode_path(@forum)
    visitor.assert_response :forbidden
    visitor.patch admin_slow_mode_path(@forum), params: { previous: "0", slow_mode_seconds: "15" }
    visitor.assert_response :forbidden
    assert_equal 0, @forum.reload.slow_mode_seconds
  end

  test "one cooldown covers new topics and replies, retaining drafts until the exact boundary" do
    freeze_time
    sign_in(@member)
    first = { submission_key: SecureRandom.uuid, body_title: "A public topic", body: "A public message" }
    assert_difference({ "Post.count" => 1, "Submission.count" => 1 }) do
      2.times do
        post forum_topics_path(@forum), params: first
        assert_redirected_to Topic.last
      end
    end
    assert_equal @forum.id, Submission.sole.source_forum_id
    assert_no_difference ["Post.count", "Submission.count"] do
      post topic_posts_path(@topic), params: @data.merge(intent: "preview")
      assert_response :success
      assert_empty Draft.all
      post topic_posts_path(@topic), params: @data
      assert_response :too_many_requests
      assert_equal "60", response.headers["Retry-After"]
      assert_includes response.body, "Your draft is saved."
      assert_select "#body", text: @data[:body]
      assert_select "input[name=draft_version][value=?]", Draft.sole.version
      assert_equal @member, Draft.sole.member
      assert_equal @topic, Draft.sole.destination
      assert_equal @data[:body], Draft.sole.body
      post topic_posts_path(@topic), params: @data.merge(body: "A stale tab")
      assert_response :conflict
      assert_equal @data[:body], Draft.sole.body
      post topic_posts_path(@topic), params: @data.merge(draft_version: Draft.sole.version, intent: "save"), as: :json
      assert_response :success
      travel 59.seconds
      post topic_posts_path(@topic), params: @data.merge(draft_version: Draft.sole.version), as: :json
      assert_response :too_many_requests
      assert_equal "1", response.headers["Retry-After"]
      assert_equal 1, response.parsed_body.fetch("retry_after")
      assert_equal Draft.sole.version, response.parsed_body.fetch("version")
    end
    travel 1.second
    assert_difference({ "Post.count" => 1, "Submission.count" => 1, "Draft.count" => -1 }) do
      post topic_posts_path(@topic), params: @data.merge(draft_version: Draft.sole.version)
      assert_response :see_other
    end
    post forum_topics_path(@forum), params: first.merge(submission_key: SecureRandom.uuid, body_title: "Next topic")
    assert_response :too_many_requests
    assert_equal "Next topic", Draft.sole.subject
  end

  test "each member and forum has a separate interval and a topic move does not move its cooldown" do
    freeze_time
    sign_in(@member)
    post topic_posts_path(@topic), params: @data
    assert_response :see_other
    other = @forum.category.forums.create!(name: "Off Topic", slow_mode_seconds: 30)
    @topic.update!(forum: other)
    assert_equal 60, @forum.posting_wait(@member)
    assert_equal 0, other.posting_wait(@member)
    post topic_posts_path(@topic), params: @data.merge(submission_key: SecureRandom.uuid, body: "Different forum")
    assert_response :see_other
    assert_equal 30, other.posting_wait(@member)
    owner = open_session
    owner.sign_in(@owner)
    owner.post topic_posts_path(@topic), params: @data.merge(submission_key: SecureRandom.uuid, body: "Owner message")
    owner.assert_response :see_other
    owner.post topic_posts_path(@topic), params: @data.merge(submission_key: SecureRandom.uuid, body: "Wait a bit")
    owner.assert_response :too_many_requests
  end
end
