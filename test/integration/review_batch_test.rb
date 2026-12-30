require "test_helper"

class ReviewBatchTest < ActionDispatch::IntegrationTest
  setup do
    @actor = create_member(name: "Birch")
    @owner = create_member(name: "Host", role: "owner")
    @first = create_member(name: "Fern")
    @second = create_member(name: "Robin")
    @forum = Category.create!(name: "Club").forums.create!(name: "Gardens", access_mode: "public")
    group = Group.create!(name: "Gardeners")
    group.members << @actor
    @grant = @forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    @one = hold(@first, "Orchids")
    @two = hold(@second, "Iris")
    @items = [@one, @two]
    sign_in(@actor)
  end

  test "preview then publish exactly once with the reviewed decision" do
    get post_reviews_path
    assert_select "input[type=checkbox][form=batch-review]", count: 2
    token = preview
    assert_equal 2, PostReview.pending.count
    assert_select "input[type=submit][value=?]", "Approve and publish 2 posts"
    assert_difference %w[Post.count Topic.count Submission.count], 2 do
      post decide_post_reviews_path, params: { token: token, decision: "declined", reason: "Good advice" }
      assert_redirected_to post_reviews_path
    end
    assert_empty PostReview.pending
    assert_equal ["Good advice", "Good advice"], PostReview.where(decision: "approved", reviewer: @actor, payload: nil).map(&:reason)
    assert_no_difference "Post.count" do
      post decide_post_reviews_path, params: { token: token, reason: "Replay" }
      assert_match(/expired/, flash[:alert])
    end
  end

  test "a second failure rolls back the first post, alert, receipt and search update" do
    token = preview
    @second.update!(suspended_at: Time.current)
    assert_no_difference %w[Post.count Topic.count Alert.count Submission.count PostReview.pending.count] do
      post decide_post_reviews_path, params: { token: token, reason: "Good advice" }
      assert_match(/No decisions/, flash[:alert])
    end
    assert_equal 0, PostSearch.new(nil, q: "Orchids").count
    assert_includes @one.reload.payload, "Orchids"
  end

  test "decline requires a reason, preserves private authorship and clears the snapshots" do
    token = preview("declined")
    post decide_post_reviews_path, params: { token: token, reason: "  " }
    assert_equal 2, PostReview.pending.count
    assert_no_difference "Post.count" do
      post decide_post_reviews_path, params: { token: token, reason: "Please stay on topic." }
    end
    assert_equal 2, PostReview.where(decision: "declined", payload: nil, reviewer: @actor).count
    delete session_path
    sign_in(@first)
    get my_submissions_path
    assert_select ".panel .row", count: 1
    assert_includes response.body, "Please stay on topic."
    assert_not_includes response.body, "Iris"
  end

  test "invalid, stale, cross-reviewer and revoked selections are rejected" do
    other = @forum.category.forums.create!(name: "Art", access_mode: "staff")
    private_item = hold(@owner, "Secret", other)
    self_item = hold(@actor, "Own")
    [[], [@one.id, @one.id], [private_item.id], [self_item.id], (1..26).to_a, ["oops"]].each do |ids|
      post selection_post_reviews_path, params: { ids: ids, decision: "approved" }
      assert_redirected_to post_reviews_path
      assert_not_includes response.body, "Secret"
    end
    token = preview
    separate = open_session
    separate.sign_in(@owner)
    separate.post decide_post_reviews_path, params: { token: token, reason: "Stolen" }
    assert_equal 4, PostReview.pending.count
    travel 16.minutes do
      post decide_post_reviews_path, params: { token: token, reason: "Late" }
      assert_match(/expired/, flash[:alert])
    end
    @one.update!(payload: @two.payload)
    post decide_post_reviews_path, params: { token: token, reason: "Stale" }
    assert_match(/expired/, flash[:alert])
    @grant.destroy!
    post decide_post_reviews_path, params: { token: token, reason: "Revoked" }
    assert_response :forbidden
    assert_equal 4, PostReview.pending.count
  end

  test "queue can reach the 26th submission" do
    24.times { |i| hold(create_member(name: "Maple#{i}"), "Maple #{i}") }
    get post_reviews_path
    assert_select ".review-heading", count: 25
    assert_select "a[rel=next]"
    get post_reviews_path(page: 2)
    assert_select ".review-heading", count: 1
    assert_includes response.body, "Maple 23"
  end

  private

  def preview(decision = "approved")
    post selection_post_reviews_path, params: { decision: decision, ids: @items.map(&:id) }
    assert_response :success
    assert_includes response.body, "Orchids"
    assert_includes response.body, "Iris"
    css_select("input[name=token]").first["value"]
  end

  def hold(member, title, forum = @forum)
    input = { body_title: title, body: "Advice for @Birch on #{title}", submission_key: SecureRandom.uuid }
    PostReview.hold!(member, forum, Composition.new(member, forum, input))
  end
end
