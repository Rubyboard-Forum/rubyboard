require "test_helper"

class PostingControlsTest < ActionDispatch::IntegrationTest
  setup do
    @settings = BoardSetting.current
    @settings.update!(review_first_post: true)
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Piper")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = @forum.start_topic(@owner, "First outing", "Morning walk")
    @data = { body: "Bring tea", submission_key: SecureRandom.uuid }
    @staff = open_session
    @staff.sign_in(@owner)
    sign_in(@writer)
  end

  test "a first topic and poll stay out of public views until one moderator approves" do
    data = @data.merge(body_title: "Picnic", poll_question: "Where?", poll_options: "Hill\nBeach")
    assert_no_difference %w[Topic.count Poll.count Alert.count Post.count] do
      2.times { post forum_topics_path(@forum), params: data }
      assert_redirected_to my_submissions_path
    end
    item = PostReview.sole
    assert_not_includes item.payload_before_type_cast, "Bring tea"
    post forum_topics_path(@forum), params: data.merge(body: "Replacement text")
    assert_response :conflict
    assert_equal "Bring tea", item.reload.fields[:body]
    get search_path(q: "Picnic")
    assert_select ".row", 0
    get post_reviews_path
    assert_response :forbidden
    patch post_review_path(item), params: { decision: "approved", reason: "OK" }
    assert_response :not_found
    @staff.get post_reviews_path
    @staff.assert_select ".body", text: "Bring tea"
    decide(item)
    assert_equal "Picnic", Poll.sole.topic.title
    assert_equal @writer, Poll.sole.member
    assert_nil item.reload.payload
    get my_submissions_path
    assert_select "a[href=?]", post_path(item.post_id)
    assert_no_difference "Post.count" do
      decide(item)
      @staff.assert_response :not_found
      post forum_topics_path(@forum), params: data
      assert_redirected_to Poll.sole.topic
    end
  end

  test "locked, suspended and revoked access stop approval, decline permits a new first post" do
    reply
    item = PostReview.sole
    @topic.update!(locked: true)
    decide(item)
    assert_nil item.reload.decision
    @topic.update!(locked: false)
    @writer.update!(suspended_at: Time.current)
    decide(item)
    assert_nil item.reload.decision
    @writer.update!(suspended_at: nil)
    @forum.update!(access_mode: "staff")
    decide(item)
    assert_nil item.reload.decision
    @forum.update!(access_mode: "inherit")
    decide(item, "declined")
    assert_nil item.reload.payload
    sign_in(@writer)
    reply(body: "A new suggestion", submission_key: SecureRandom.uuid)
    assert_equal 1, PostReview.pending.count
  end

  test "two moderators cannot publish the same first post twice" do
    reply
    case_id = PostReview.sole
    group = Group.create!(name: "Guides")
    other = create_member(name: "Scout")
    group.memberships.create!(member: other)
    @forum.update!(access_mode: "public")
    @forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    second = open_session
    second.sign_in(other)
    second.get post_reviews_path
    second.assert_select ".body", text: "Bring tea"
    @staff.get post_reviews_path
    second.patch post_review_path(case_id), params: { decision: "approved", reason: "Legitimate" }
    assert_equal other, case_id.reload.reviewer
    assert_no_difference "Post.count" do
      decide(case_id, "declined")
      @staff.assert_response :not_found
    end
    assert_equal "approved", case_id.reload.decision
  end

  test "read only preserves drafts and denies publishing, editing, removing, voting and signups" do
    original = @topic.posts.create!(member: @writer, body: "Keep me")
    poll = Poll.create!(topic: @topic, member: @owner, question: "When?", options: %w[Early Late])
    @settings.update!(read_only: true)
    reply
    assert_response :unprocessable_content
    reply(intent: "save")
    assert_equal "Bring tea", Draft.sole.body
    patch post_path(original), params: { revision_number: 0, body: "No" }
    assert_response :unprocessable_content
    delete post_path(original), params: { revision_number: 0 }
    assert_response :unprocessable_content
    assert_equal "Keep me", original.reload.body
    post poll_votes_path(@topic), params: { choice: 1 }
    assert_response :unprocessable_content
    assert_empty poll.votes
    guest = open_session
    guest.post registration_path, params: { name: "Rookie" }
    guest.assert_response :unprocessable_content
  end

  test "repeat submissions, limits on links and a burst of unique messages" do
    @settings.update!(review_first_post: false, links_per_post: 1, posts_per_minute: 3)
    reply(body: "https://a.org https://b.org")
    assert_response :unprocessable_content
    reply
    assert_response :see_other
    reply
    assert_response :see_other
    reply(body: " bring  TEA ", submission_key: SecureRandom.uuid)
    assert_response :too_many_requests
    2.times { |i| reply(body: "Another #{i}", submission_key: SecureRandom.uuid) }
    assert_no_difference "Post.count" do
      10.times do |i|
        reply(body: "Burst #{i}", submission_key: SecureRandom.uuid)
        assert_response :too_many_requests
        assert_equal "60", response.headers["Retry-After"]
      end
    end
    travel 61.seconds do
      reply(body: "After cooling down", submission_key: SecureRandom.uuid)
      assert_response :see_other
    end
  end

  private

  def decide(item, decision = "approved")
    @staff.patch post_review_path(item), params: { decision: decision, reason: "Reviewed the message" }
  end

  def reply(**data)
    post topic_posts_path(@topic), params: @data.merge(data)
  end
end
