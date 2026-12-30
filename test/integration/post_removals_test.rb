require "test_helper"

class PostRemovalsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @author = create_member(name: "Writer")
    @reader = create_member(name: "Watcher")
    @moderator = create_member(name: "Steward")
    @forum = Category.create!(name: "Community").forums.create!(name: "Hall", access_mode: "public")
    @group = Group.create!(name: "Stewards")
    @group.members << @moderator
    @grant = @forum.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@author, "Lighthouse discussion", "First post")
    @entry = @topic.posts.create!(member: @author, body: "Amberjack @Watcher")
  end

  test "owners can delete and restore their own old locked announcement from the toolbar" do
    topic = @forum.start_topic(@owner, "Schedule", "Friday meeting")
    entry = topic.posts.sole
    entry.update_column(:created_at, 2.days.ago)
    topic.update!(pinned: true, board_pin: true, locked: true)
    sign_in @owner
    get topic_path(topic)
    assert_select ".post-tool.hide[title=?][href=?]", "Delete post", new_post_removal_path(entry)
    get new_post_removal_path(entry)
    assert_select "h1", "Delete post"
    assert_includes response.body, "You can restore it"
    assert_no_difference "Post.with_removed.count" do
      post post_removal_path(entry), params: { reason: "Out of date", revision: PostRemoval.revision(entry) }
      assert_redirected_to moderation_log_path
    end
    get topic_path(topic)
    assert_response :not_found
    get moderation_log_path(filter: "hidden")
    assert_select "h2", "Deleted posts"
    assert_select "a[href=?]", edit_post_removal_path(entry, log_return: "1", log_filter: "hidden")
    get edit_post_removal_path(entry)
    patch post_removal_path(entry), params: { reason: "Still relevant", revision: css_select("input[name=revision]").first["value"] }
    assert_response :see_other
    get topic_path(topic)
    assert_response :success
    assert_includes response.body, "Friday meeting"
  end

  test "a hidden reply leaves public views, search, mentions and edit history and returns in place" do
    @entry.revise!(@author, "Amberjack revised @Watcher", revision: 0)
    assert_equal 1, Alert.visible_to(@reader).count
    assert_equal 1, PostSearch.new(nil, q: "Amberjack").count
    sign_in @moderator
    get new_post_removal_path(@entry)
    assert_response :success
    assert_includes response.body, "Amberjack revised"
    revision = css_select("input[name=revision]").first["value"]
    post post_removal_path(@entry), params: { reason: "  Personal <details>  ", actor_id: @author.id, revision: revision }
    assert_redirected_to moderation_log_path
    follow_redirect!
    event = ModerationEvent.last
    assert_equal ["hide_post", @moderator, @entry.id, "Personal <details>"], [event.action, event.actor, event.target_id, event.reason]
    refute_includes event.reason_before_type_cast, "Personal"
    assert_includes response.body, "Personal &lt;details&gt;"
    assert_select "a[href=?]", edit_post_removal_path(@entry)
    assert_equal [@topic.posts.first.id], @topic.posts.reload.pluck(:id)
    assert_equal @topic.posts.first.created_at, @topic.reload.updated_at
    assert_equal 1, ForumTree.new(nil).post_count
    assert_equal 1, @author.posts.count
    assert_empty Alert.visible_to(@reader)
    assert_equal 0, PostSearch.new(@owner, q: "Amberjack").count
    assert_not indexed?(@entry)
    PostSearch::Index.rebuild!
    assert_not indexed?(@entry)
    assert_raises(ActiveRecord::RecordNotFound) { @entry.revise!(@author, "bad", revision: 1) }

    delete session_path
    sign_in @author
    [post_path(@entry), edit_post_path(@entry), history_post_path(@entry), topic_path(@topic, quote: @entry.id)].each do |url|
      get url
      assert_response :not_found
    end
    [member_path(@author), topic_path(@topic)].each do |url|
      get url
      assert_response :success
      refute_includes response.body, "Amberjack"
      refute_includes response.body, "Personal"
    end

    delete session_path
    sign_in @owner
    get edit_post_removal_path(@entry)
    assert_response :success
    assert_includes response.body, "Amberjack revised"
    revision = css_select("input[name=revision]").first["value"]
    patch post_removal_path(@entry), params: { revision: revision, reason: "Reviewed." }
    assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{@entry.id}")
    assert_equal ["restore_post", @owner], [ModerationEvent.last.action, ModerationEvent.last.actor]
    assert_equal 1, Post.find(@entry.id).revisions.count
    assert_equal [@entry.id], Alert.visible_to(@reader).pluck(:post_id)
    assert_equal [@entry.id], PostSearch.new(nil, q: "Amberjack").posts.pluck(:id)
    assert indexed?(@entry)
    get moderation_log_path(filter: "hidden")
    assert_select ".moderation-log .row", 0
    get moderation_log_path
    assert_select ".moderation-log .row", 2
    assert_select "a[href=?]", edit_post_removal_path(@entry), count: 0
  end

  test "the last visible post takes the title and all routes out of public circulation" do
    TopicFollow.create!(member: @reader, topic: @topic, kind: "bookmark")
    Draft.create!(member: @reader, destination: @topic, body: "In progress", version: "v", submission_key: SecureRandom.uuid)
    first = @topic.posts.first
    hide(first)
    assert Topic.visible_to(nil).exists?(@topic.id)
    hidden = hide(@entry)
    assert_not Topic.visible_to(@owner).exists?(@topic.id)
    assert_equal 0, ForumTree.new(@reader).topic_count
    assert_empty Topic.unread_by(@reader)
    assert_empty Draft.visible_to(@reader)
    assert_empty TopicFollow.topics_for(@reader, "bookmark")
    assert_equal 0, PostSearch.new(nil, q: "Lighthouse").count
    sign_in @reader
    [root_path, forum_path(@forum), new_posts_path, member_path(@author), drafts_path, bookmarks_path, alerts_path].each do |url|
      get url
      assert_response :success
      refute_includes response.body, @topic.title
    end
    get topic_path(@topic)
    assert_response :not_found
    post topic_posts_path(@topic), params: { body: "Revive" }
    assert_response :not_found
    PostRemoval.change!(hidden, actor: @owner, revision: PostRemoval.revision(hidden), restore: true, reason: "Reviewed")
    assert Topic.visible_to(nil).exists?(@topic.id)
    assert_equal [@entry.id], @topic.posts.reload.pluck(:id)
    assert_equal 1, Draft.visible_to(@reader).count
    assert_equal 1, TopicFollow.topics_for(@reader, "bookmark").count
  end

  test "ordinary readers and moderators of another forum cannot access hidden material or make decisions" do
    get moderation_log_path
    assert_redirected_to new_session_path
    sign_in @author
    get moderation_log_path
    assert_response :forbidden
    get new_post_removal_path(@entry)
    assert_response :not_found
    post post_removal_path(@entry), params: { reason: "Forged", revision: PostRemoval.revision(@entry) }
    assert_response :not_found
    hidden = hide(@entry)
    get edit_post_removal_path(@entry)
    assert_response :not_found
    patch post_removal_path(@entry), params: { reason: "Forged", revision: PostRemoval.revision(hidden) }
    assert_response :not_found
    assert Post.removed.exists?(@entry.id)
    @grant.destroy!
    assert_raises(ForumWrite::Forbidden) do
      PostRemoval.change!(hidden, actor: @moderator, revision: PostRemoval.revision(hidden), restore: true, reason: "Stale access")
    end
    assert_equal 1, ModerationEvent.count
  end

  test "stale and invalid decisions do not alter posts or add log entries" do
    sign_in @moderator
    revision = PostRemoval.revision(@entry)
    ["   ", "a" * 501].each do |reason|
      post post_removal_path(@entry), params: { revision: revision, reason: reason }
      assert_response :unprocessable_content
    end
    @entry.revise!(@author, "Edited after review", revision: 0)
    post post_removal_path(@entry), params: { revision: revision, reason: "Spam" }
    assert_response :conflict
    assert_equal 0, ModerationEvent.count
    assert Post.exists?(@entry.id)
    @topic.update!(pinned: true, board_pin: true)
    post post_removal_path(@entry), params: { revision: PostRemoval.revision(@entry), reason: "Spam" }
    assert_response :forbidden
    hidden = hide(@entry)
    get edit_post_removal_path(hidden)
    assert_response :forbidden
    get moderation_log_path(filter: "hidden")
    assert_select "a[href=?]", edit_post_removal_path(hidden, log_return: "1", log_filter: "hidden"), count: 0
  end

  test "cross-forum entries require moderator access to both forums" do
    other = @forum.category.forums.create!(name: "Workshop", access_mode: "public")
    entry = other.start_topic(@author, "Other thread", "Private evidence").posts.first
    hide(entry)
    event = ModerationEvent.record!(actor: @owner, action: :move_topic, target: @topic, forum: @forum,
      reason: "Private decision", related_forum: other)
    assert_raises(ActiveRecord::ReadOnlyRecord) { event.update!(reason: "Replacement") }
    assert_equal 2, ModerationEvent.visible_to(@owner).count
    sign_in @moderator
    get moderation_log_path
    assert_response :success
    refute_includes response.body, "Private decision"
    assert_select ".moderation-log .row", 0
    get edit_post_removal_path(entry)
    assert_response :not_found
    other.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true, can_moderate: true)
    get moderation_log_path
    assert_includes response.body, "Private decision"
    assert_select ".moderation-log .row", 2
  end

  test "an old restore form cannot reverse a later decision" do
    first = hide(@entry)
    revision = PostRemoval.revision(first)
    restored = PostRemoval.change!(first, actor: @owner, revision: revision, restore: true, reason: "Cleared")
    current = hide(restored)
    sign_in @moderator
    patch post_removal_path(@entry), params: { revision: revision, reason: "Old decision" }
    assert_response :conflict
    assert Post.removed.exists?(@entry.id)
    assert_equal 3, ModerationEvent.count
    get moderation_log_path
    assert_select "a[href=?]", edit_post_removal_path(@entry), count: 1
    assert_select "#moderation_event_#{current.removal_event_id} a[href=?]", edit_post_removal_path(@entry)
  end

  test "a hidden post cannot be restored into a different audience" do
    hidden = hide(@entry)
    @topic.update!(forum: @forum.category.forums.create!(name: "Elsewhere"))
    sign_in @owner
    get edit_post_removal_path(hidden)
    assert_response :not_found
    patch post_removal_path(hidden), params: { revision: PostRemoval.revision(hidden), reason: "Moved" }
    assert_response :not_found
    assert_raises(ForumWrite::Forbidden) do
      current = Post.removed.find(hidden.id)
      PostRemoval.change!(current, actor: @owner, revision: PostRemoval.revision(current), restore: true, reason: "Moved")
    end
    assert Post.removed.exists?(@entry.id)
    assert_equal 1, ModerationEvent.count
  end

  private

  def hide(entry)
    PostRemoval.change!(entry, actor: @owner, revision: PostRemoval.revision(entry), restore: false, reason: "Review")
  end

  def indexed?(post)
    Post.with_connection do |db|
      key = db.adapter_name == "PostgreSQL" ? "post_id" : "rowid"
      db.select_value("SELECT COUNT(*) FROM post_search_index WHERE #{key} = #{db.quote(post.id)}").positive?
    end
  end
end
