require "test_helper"

class ForumWritesTest < ActionDispatch::IntegrationTest
  setup do
    @actor = create_member(name: "Willow")
    @author = create_member(name: "Birch")
    @group = Group.create!(name: "Internal team", color: "#b14735", badge: "Guide")
    @membership = @group.memberships.create!(member: @actor)
    @category = Category.create!(name: "Community")
    @forum = @category.forums.create!(name: "Trail maps", access_mode: "groups")
    @grant = @forum.forum_grants.create!(group: @group, audience: "group", can_view: true, can_read: true)
    @topic = @forum.start_topic(@author, "Trail report", "Alder lookout")
    @reply = @topic.posts.create!(member: @actor, body: "Turn at the old bridge")
    @poll = Poll.create!(topic: @topic, member: @author, question: "Which trail?", options: %w[River Hills])
    @data = { submission_key: SecureRandom.uuid, body: "Bring a map", body_title: "Supplies" }
    sign_in(@actor)
  end

  test "read access by itself never allows posting, voting, editing or autosaving" do
    get topic_path(@topic, quote: @reply.id)
    assert_response :success
    assert_select "#composer, .quote-post, #poll input[type=radio]", count: 0
    assert_select "a[href=?]", edit_post_path(@reply), count: 0
    get new_forum_topic_path(@forum)
    assert_response :forbidden
    assert_no_difference %w[Topic.count Post.count Draft.count PostRevision.count PollVote.count Submission.count] do
      %w[preview save publish].each do |intent|
        post forum_topics_path(@forum), params: @data.merge(intent: intent)
        assert_response :forbidden
        post topic_posts_path(@topic), params: @data.merge(intent: intent), as: :json
        assert_response :forbidden
      end
      post poll_votes_path(@topic), params: { choice: 1 }
      assert_response :forbidden
      patch post_path(@reply), params: { revision_number: 0, body: "Denied" }
      assert_response :forbidden
      delete post_path(@reply), params: { revision_number: 0 }
      assert_response :forbidden
    end
    assert_equal "Turn at the old bridge", @reply.reload.body
  end

  test "independent topic, reply, and author-edit permissions are enforced" do
    @grant.update!(can_create_topic: true)
    get new_forum_topic_path(@forum)
    assert_response :success
    assert_difference "Topic.count" do
      post forum_topics_path(@forum), params: @data
      assert_response :see_other
    end
    post topic_posts_path(@topic), params: @data.merge(submission_key: SecureRandom.uuid)
    assert_response :forbidden
    @grant.update!(can_create_topic: false, can_reply: true)
    post forum_topics_path(@forum), params: @data.merge(submission_key: SecureRandom.uuid)
    assert_response :forbidden
    assert_difference "Post.count" do
      post topic_posts_path(@topic), params: @data.merge(submission_key: SecureRandom.uuid)
      assert_response :see_other
    end
    post poll_votes_path(@topic), params: { choice: 1 }
    assert_equal 1, @poll.votes.count
    @grant.update!(can_reply: false, can_edit: true)
    patch post_path(@reply), params: { revision_number: 0, body: "By the footbridge" }
    assert_response :see_other
    assert_equal "By the footbridge", @reply.reload.body
    patch post_path(@topic.posts.first), params: { revision_number: 0, body: "Wrong author" }
    assert_response :forbidden
  end

  test "access revoked after composing denies stale form and rechecks under lock" do
    @grant.update!(can_create_topic: true, can_reply: true, can_edit: true)
    get topic_path(@topic)
    assert_select "#composer"
    composed = Composition.new(@actor, @topic, @data)
    ForumAccess.with_request_cache do
      assert ForumAccess.for(@actor).allowed?(@forum, :reply)
      @membership.destroy!
      assert_no_difference %w[Topic.count Post.count Draft.count Submission.count PostRevision.count] do
        assert_raises(ActiveRecord::RecordNotFound) { composed.save! }
        assert_raises(ActiveRecord::RecordNotFound) { composed.publish! }
        assert_raises(ActiveRecord::RecordNotFound) { @reply.revise!(@actor, "No", revision: 0) }
      end
    end
    post topic_posts_path(@topic), params: @data
    assert_response :not_found
    post forum_topics_path(@forum), params: @data
    assert_response :not_found
    get post_path(@reply)
    assert_response :not_found
    post poll_votes_path(@topic), params: { choice: 1 }
    assert_response :not_found
    assert_empty @poll.votes
  end

  test "a scoped moderator can manage local topics and polls but cannot use owner actions" do
    @grant.update!(can_moderate: true)
    get topic_path(@topic)
    assert_select "a[href=?]", edit_topic_path(@topic)
    get edit_topic_path(@topic)
    assert_response :success
    assert_select "option[value=board]", count: 0
    patch topic_path(@topic), params: { title: "Trail guide", reason: "Update topic placement and replies", pin_scope: "forum", locked: "1" }
    assert_response :see_other
    assert @topic.reload.locked?
    assert_equal "forum", @topic.pin_scope
    @topic.update!(board_pin: true)
    post close_poll_path(@topic)
    assert_response :forbidden
    assert_not @poll.reload.closed?
    @topic.update!(board_pin: false)
    post close_poll_path(@topic)
    assert @poll.reload.closed?
    patch topic_path(@topic), params: { title: "Global", reason: "Update topic placement and replies", pin_scope: "board" }
    assert_response :forbidden
    assert_equal "forum", @topic.reload.pin_scope
    @topic.update!(board_pin: true)
    patch topic_path(@topic), params: { title: "Unpin", reason: "Update topic placement and replies", pin_scope: "none" }
    assert_response :forbidden
    assert @topic.reload.board_pin?
    other = @category.forums.create!(name: "Public").start_topic(@author, "Other", "Original")
    patch topic_path(other), params: { title: "Try elsewhere", reason: "Update topic placement and replies", pin_scope: "forum", locked: "1" }
    assert_response :forbidden
    assert_not other.reload.locked?
    get administration_path
    assert_response :forbidden
    get history_post_path(@topic.posts.first)
    assert_response :forbidden
    get edit_forum_path(@forum)
    assert_response :forbidden
  end

  test "a hidden resource and a nonexistent ID have the same generic response" do
    @membership.destroy!
    get topic_path(@topic)
    assert_response :not_found
    denied = response.body
    assert_not_includes denied, @forum.name
    assert_not_includes denied, @topic.title
    assert_select "a[href=?]", root_path
    get topic_path(@topic.id + 100_000)
    assert_response :not_found
    assert_equal denied, response.body
    get topic_path(@topic), as: :json
    assert_response :not_found
    assert_empty response.body
  end

  test "an owner can create a private subforum without making its name public" do
    root = @category.forums.create!(name: "Lobby")
    owner = open_session
    owner.sign_in(create_member(name: "Host", role: "owner"))
    owner.get new_forum_subforum_path(root)
    owner.assert_select "select[name='forum[access_mode]']"
    owner.post forum_subforums_path(root), params: { forum: { name: "Back room", access_mode: "groups" } }
    owner.assert_response :see_other
    child = root.children.sole
    assert_equal "groups", child.access_mode
    get forum_path(root)
    assert_not_includes response.body, child.name
    get forum_path(child)
    assert_response :not_found
    assert_no_difference "Forum.count" do
      owner.post forum_subforums_path(root), params: { forum: { name: "Invalid", access_mode: ["staff"] } }
      owner.assert_response :unprocessable_content
    end
  end

  test "only an explicit badge is shown on posts and profiles" do
    Group.create!(name: "Unlisted helpers").memberships.create!(member: @actor)
    [topic_path(@topic), member_path(@actor), members_path].each do |path|
      get path
      assert_response :success
      assert_select ".member-badge", text: "Guide"
      assert_select ".member-badge path[fill=?]", "#b14735"
      assert_not_includes response.body, "Internal team"
      assert_not_includes response.body, "Unlisted helpers"
    end
    @group.update!(badge: "")
    get topic_path(@topic)
    assert_select ".member-badge", count: 0
  end
end
