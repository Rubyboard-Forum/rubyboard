require "test_helper"

class SubmissionWithdrawalTest < ActionDispatch::IntegrationTest
  setup do
    BoardSetting.current.update!(review_first_post: true)
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Piper")
    @other = create_member(name: "Hazel")
    @forum = Category.create!(name: "Club").forums.create!(name: "Private workshop", access_mode: "groups")
    @public_forum = @forum.category.forums.create!(name: "Public hall")
    group = Group.create!(name: "Members")
    group.members << @writer
    @grant = @forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true,
      can_create_topic: true, can_reply: true, can_edit: true)
    @data = { body_title: "Hidden title", body: "Hidden body", submission_key: SecureRandom.uuid }
    sign_in(@writer)
    post forum_topics_path(@forum), params: @data
    assert_redirected_to my_submissions_path
    @review = PostReview.sole
  end

  test "revoked access retains only private status and permits withdrawal and another submission" do
    @grant.destroy!
    get root_path
    assert_select "a[href=?]", my_submissions_path
    get my_submissions_path
    assert_includes response.body, "Waiting for review"
    assert_not_includes response.body, "Private workshop"
    assert_not_includes response.body, "Hidden title"
    assert_not_includes response.body, "Hidden body"
    assert_select "form[action=?]", withdraw_post_review_path(@review)
    assert_no_difference %w[Post.count Topic.count Alert.count Submission.count] do
      patch withdraw_post_review_path(@review)
      assert_redirected_to my_submissions_path
    end
    assert_equal "withdrawn", @review.reload.decision
    assert_nil @review.payload
    get my_submissions_path
    assert_includes response.body, "Withdrawn"
    assert_not_includes response.body, "Private workshop"
    assert_select "form[action=?]", withdraw_post_review_path(@review), count: 0
    post forum_topics_path(@public_forum), params: @data.merge(body_title: "New discussion", body: "Another post", submission_key: SecureRandom.uuid)
    assert_redirected_to my_submissions_path
    assert_equal 1, PostReview.pending.where(member: @writer).count
  end

  test "another member cannot withdraw or read this review and an old approval token cannot win after withdrawal" do
    guest = open_session
    guest.sign_in(@other)
    guest.patch withdraw_post_review_path(@review)
    guest.assert_response :not_found
    guest.get my_submissions_path
    guest.assert_select ".panel .row", count: 0
    moderator = open_session
    moderator.sign_in(@owner)
    moderator.post selection_post_reviews_path, params: { ids: [@review.id], decision: "approved" }
    token = moderator.css_select("input[name=token]").first["value"]
    patch withdraw_post_review_path(@review)
    assert_no_difference "Post.count" do
      moderator.post decide_post_reviews_path, params: { token: token, reason: "Approve" }
      moderator.assert_redirected_to post_reviews_path
      moderator.patch post_review_path(@review), params: { decision: "approved", reason: "Approve individually" }
      moderator.assert_response :not_found
    end
    assert_equal "withdrawn", @review.reload.decision
  end

  test "a stale withdrawal cannot remove a post that was approved" do
    @review.decide!(@owner, "approved", "Legitimate")
    assert_no_difference %w[Post.count Topic.count] do
      patch withdraw_post_review_path(@review)
      assert_response :not_found
    end
    assert_equal "approved", @review.reload.decision
    assert Post.exists?(@review.post_id)
  end
end
