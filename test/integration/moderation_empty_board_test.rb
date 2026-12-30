require "test_helper"

class ModerationEmptyBoardTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Owner", role: "owner")
    @member = create_member(name: "Reader")
  end

  test "a newly installed owner can open the linked moderation tools before creating a forum" do
    sign_in(@owner)
    get moderation_center_path
    assert_response :success
    assert_includes response.body, "No forums have been created yet."
    assert_select "a[href=?]", post_reviews_path
    assert_select "a[href=?]", forum_bans_path
    assert_select "a[href=?]", spam_cleanup_batches_path
    assert_select "form[action=?]", spam_cleanup_path

    {
      post_reviews_path => "No posts are waiting for review.",
      forum_bans_path => "No active bans on this page.",
      spam_cleanup_batches_path => "No cleanup receipts are available.",
      spam_cleanup_path => "Find recent posts by a member",
      moderation_reports_path => "No cases in this queue.",
      moderation_reports_path(queue: "appeals") => "No cases in this queue.",
      moderation_log_path => "No actions recorded."
    }.each do |path, text|
      get path
      assert_response :success, path
      assert_includes response.body, text
    end

    get spam_cleanup_path(member_name: @member.name)
    assert_response :success
    assert_includes response.body, "No eligible posts found in your forums."
    get admin_spam_settings_path
    assert_response :success
    assert_select "a[href=?]", post_reviews_path(filter: "flagged"), text: "0 flagged posts waiting for review"

    delete session_path
    sign_in(@member)
    [moderation_center_path, post_reviews_path, forum_bans_path, spam_cleanup_batches_path, spam_cleanup_path,
      moderation_reports_path, moderation_log_path].each do |path|
      get path
      assert_response :forbidden, path
    end
  end

  test "the spam dashboard counts only flagged items the owner can review" do
    forum = Category.create!(name: "Club").forums.create!(name: "Discussion")
    former_member = create_member(name: "NewOwner")
    own = PostReview.hold!(former_member, forum,
      Composition.new(former_member, forum, { body_title: "Own held topic", body: "Own flagged post", submission_key: SecureRandom.uuid }),
      spam_signal: "links")
    other = PostReview.hold!(@member, forum,
      Composition.new(@member, forum, { body_title: "Other held topic", body: "Other flagged post", submission_key: SecureRandom.uuid }),
      spam_signal: "phrase")
    former_member.update!(role: "owner")
    sign_in(former_member)
    get admin_spam_settings_path
    assert_response :success
    assert_select "a[href=?]", post_reviews_path(filter: "flagged"), text: "1 flagged post waiting for review"
    get post_reviews_path
    assert_response :success
    assert_includes response.body, "Other flagged post"
    refute_includes response.body, "Own flagged post"
    assert_select "form[action=?]", post_review_path(other)
    assert_select "form[action=?]", post_review_path(own), count: 0
  end
end
