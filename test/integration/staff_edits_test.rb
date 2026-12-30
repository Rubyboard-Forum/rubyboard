require "test_helper"

class StaffEditsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Beech")
    @peer = create_member(name: "Aspen")
    @author = create_member(name: "Maple")
    @category = Category.create!(name: "Gardening")
    @forum = @category.forums.create!(name: "Trees", access_mode: "public")
    @group = Group.create!(name: "Tree team")
    @group.members << [@moderator, @peer]
    grant(@forum)
    @topic = @forum.start_topic(@author, "Leaves", "Original phrase", markup: "plain")
    @post = @topic.posts.sole
    @reason = "Redacted a private phone number"
  end

  test "moderator previews and saves with a private audit reason and author-only history" do
    @post.update_column(:created_at, 2.days.ago)
    @topic.update!(locked: true)
    sign_in(@moderator)
    get topic_path(@topic)
    assert_select "a[href=?]", edit_staff_post_path(@post)
    get edit_staff_post_path(@post)
    assert_response :success
    assert_select "form[action=?] input[name=reason][required]", staff_post_path(@post)
    assert_select "#composer textarea[name=body]", text: @post.body
    assert_select "#composer input[name=revision][value=?]", revision
    assert_select "#composer input[name=draft_version], a[href=?]", history_post_path(@post), count: 0
    before_edit = @topic.reload.updated_at
    assert_no_difference ["PostRevision.count", "ModerationEvent.count", "Draft.count"] do
      submit(intent: "preview")
      assert_response :success
      assert_select "#preview .body strong", text: "Revised"
      assert_select "input[name=reason][value=?]", @reason
    end
    assert_difference ["PostRevision.count", "ModerationEvent.count"], 1 do
      submit(member_id: @moderator.id, actor_id: @owner.id, topic_id: -1)
      assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{@post.id}")
    end
    assert_equal before_edit, @topic.reload.updated_at
    assert_equal [@author.id, @topic.id, "**Revised**", "markdown", 1],
      @post.reload.values_at(:member_id, :topic_id, :body, :markup, :revision_number)
    assert_includes Post.staff_edited_ids([@post]), @post.id
    previous = @post.revisions.sole
    assert_equal ["Original phrase", "plain"], [previous.body, previous.markup]
    refute_includes previous.body_before_type_cast, previous.body
    event = ModerationEvent.sole
    assert_equal ["edit_post", "Post", @post.id, @moderator, @forum, @reason],
      [event.action, event.target_type, event.target_id, event.actor, event.forum, event.reason]
    refute_includes event.reason_before_type_cast, @reason
    get moderation_log_path
    assert_includes response.body, @reason
    get history_post_path(@post)
    assert_response :forbidden
    get search_path(q: "Original")
    assert_select "p", text: "No posts found."
    delete session_path
    sign_in(@author)
    get history_post_path(@post)
    assert_response :success
    assert_includes response.body, previous.body
    assert_not_includes response.body, @reason
    get topic_path(@topic)
    assert_select ".post-actions span", text: "Edited by staff"
    assert_select "a[href=?]", history_post_path(@post)
    assert_select "a[href=?]", edit_staff_post_path(@post), count: 0
    assert_not_includes response.body, @reason
    assert_not_includes response.body, previous.body
    guest = open_session
    guest.get topic_path(@topic)
    guest.assert_select ".post-actions span", text: "Edited by staff"
    guest.assert_select "a[href=?]", history_post_path(@post), count: 0
    assert_not_includes guest.response.body, @reason
  end

  test "guests, ordinary members, authors and out-of-scope moderators cannot staff-edit" do
    get edit_staff_post_path(@post)
    assert_redirected_to new_session_path
    submit
    assert_redirected_to new_session_path
    assert_no_difference ["ModerationEvent.count", "PostRevision.count"] do
      [@author, create_member(name: "Member")].each do |actor|
        sign_in(actor)
        deny(@post)
        delete session_path
      end
      sign_in(@moderator)
      elsewhere = @category.forums.create!(name: "Flowers", access_mode: "public")
      deny(elsewhere.start_topic(@author, "Unrelated", "Elsewhere").posts.sole)
      private_forum = @category.forums.create!(name: "Staff", access_mode: "staff")
      deny(private_forum.start_topic(@author, "Closed", "Hidden").posts.sole, :not_found)
      [@owner, @peer, @moderator].each { |member| deny(@topic.posts.create!(member: member, body: "Protected")) }
      @topic.update!(pinned: true, board_pin: true)
      deny(@post)
    end
  end

  test "owners can edit a moderator's board-wide announcement" do
    protected_post = @topic.posts.create!(member: @moderator, body: "Public notice")
    @topic.update!(pinned: true, board_pin: true)
    sign_in(@owner)
    get edit_staff_post_path(protected_post)
    assert_response :success
    patch staff_post_path(protected_post), params: { revision: PostRemoval.revision(protected_post), body: "Updated",
      markup: "plain", reason: @reason }
    assert_response :see_other
    assert_equal "Updated", protected_post.reload.body
    assert_equal @owner, ModerationEvent.sole.actor
    get history_post_path(protected_post)
    assert_response :forbidden
  end

  test "owner pencil switches from author editing to audited editing without exposing self sanctions" do
    own = @topic.posts.create!(member: @owner, body: "Old notice")
    sign_in(@owner)
    get topic_path(@topic)
    assert_select "#post-#{own.id} .post-tool.edit[href=?]", edit_post_path(own)
    assert_select "#post-#{own.id} .post-tool.warn, #post-#{own.id} .post-tool.ban", count: 0

    own.update_column(:created_at, 3.days.ago)
    get topic_path(@topic)
    assert_select "#post-#{own.id} .post-tool.edit[href=?]", edit_staff_post_path(own)
    @topic.update!(locked: true, pinned: true, board_pin: true)
    get topic_path(@topic)
    assert_select "#post-#{own.id} .post-tool.edit[href=?]", edit_staff_post_path(own)
    assert_select "#post-#{own.id} .post-tool.warn, #post-#{own.id} .post-tool.ban", count: 0
    assert_select "#post-#{own.id} .post-tool.hide[title=?]", "Delete post"
    get edit_staff_post_path(own)
    assert_response :success
    assert_select "h1", "Edit your post"
    patch staff_post_path(own), params: { revision: PostRemoval.revision(own.reload), body: "New notice",
      markup: "plain", reason: "Changed the meeting date" }
    assert_response :see_other
    assert_equal "New notice", own.reload.body
    assert_equal "Old notice", own.revisions.sole.body
    assert_equal @owner, ModerationEvent.sole.actor
    get new_post_warning_path(own)
    assert_response :forbidden
    get new_post_forum_ban_path(own)
    assert_response :forbidden
    BoardSetting.current.update!(read_only: true)
    get topic_path(@topic)
    assert_select ".post-tool.edit", count: 0
    get edit_staff_post_path(own)
    assert_response :unprocessable_content
  end

  test "an inherited peer grant and newly acquired rights protect authors inside the transaction" do
    child = @category.forums.create!(name: "Bonsai", parent: @forum, access_mode: "inherit")
    inherited = child.start_topic(@peer, "Pines", "Peer reply").posts.sole
    sign_in(@moderator)
    deny(inherited)
    get edit_staff_post_path(@post)
    assert_response :success
    stale = revision
    @group.members << @author
    submit(revision: stale)
    assert_response :forbidden
    assert_raises(ForumWrite::Forbidden) do
      @post.staff_revise!(@moderator, "Overwrite", revision: stale, reason: @reason, markup: "plain")
    end
    @group.members.delete(@author)
    @group.members.delete(@moderator)
    submit(revision: stale)
    assert_response :forbidden
    assert_empty ModerationEvent.all
    assert_equal "Original phrase", @post.reload.body
  end

  test "newer edits and moves between two moderated forums require fresh review" do
    sign_in(@moderator)
    stale = revision
    @post.revise!(@author, "Newer reply", revision: 0)
    assert_no_difference ["ModerationEvent.count", "PostRevision.count"] do
      submit(revision: stale)
      assert_response :conflict
      assert_select "textarea[name=body]", text: "**Revised**"
      assert_select ".body", text: "Newer reply"
      stale = revision
      elsewhere = @category.forums.create!(name: "Woody plants", access_mode: "public")
      grant(elsewhere)
      @topic.update!(forum: elsewhere)
      submit(revision: stale, intent: "preview")
      assert_response :conflict
      submit(revision: stale)
      assert_response :conflict
      assert_select "input[name=revision][value=?]", revision
      @topic.update!(forum: @category.forums.create!(name: "Private", access_mode: "staff"))
      submit(revision: stale)
      assert_response :not_found
      assert_not_includes response.body, "Newer reply"
    end
  end

  test "no audit or revision is left after validation failures, stale inputs, no-op or read-only mode" do
    sign_in(@moderator)
    assert_no_difference ["ModerationEvent.count", "PostRevision.count"] do
      submit(revision: nil)
      assert_response :conflict
      [{ reason: "" }, { reason: " " }, { reason: nil }, { reason: "x" * 501 }, { markup: "html" },
       { body: "" }, { body: "x" * 10_001 }].each do |bad|
        submit(**bad)
        assert_response :unprocessable_content
      end
      submit(body: @post.body, markup: "plain")
      assert_response :see_other
      settings = BoardSetting.current
      settings.update!(links_per_post: 0)
      submit(body: "https://example.test")
      assert_response :unprocessable_content
      settings.update!(read_only: true)
      submit
      assert_response :unprocessable_content
    end
    assert_equal 0, @post.reload.revision_number
  end

  private

  def grant(forum)
    forum.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true, can_moderate: true)
  end

  def revision = PostRemoval.revision(@post.reload)

  def submit(**changes)
    patch staff_post_path(@post), params: { body: "**Revised**", markup: "markdown", reason: @reason,
      revision: revision }.merge(changes)
  end

  def deny(post, status = :forbidden)
    get edit_staff_post_path(post)
    assert_response status
    patch staff_post_path(post), params: { body: "Changed", markup: "plain", reason: @reason, revision: PostRemoval.revision(post) }
    assert_response status
  end
end
