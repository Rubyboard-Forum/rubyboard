require "test_helper"

class PostWarningsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @mod = create_member(name: "Parker")
    @peer = create_member(name: "Linden")
    @author = create_member(name: "Ada")
    @forum = Category.create!(name: "Club").forums.create!(name: "Harbour", access_mode: "public")
    @team = Group.create!(name: "Review team")
    @team.members << [@mod, @peer]
    @forum.forum_grants.create!(audience: "group", group: @team, can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@author, "Picnic", "First post <unsafe>")
    @post = @topic.posts.sole
    @message = "Please avoid <personal> comments."
  end

  test "a moderator issues one private warning with a snapshot, audit entry and independent appeal" do
    sign_in @mod
    get new_post_warning_path(@post)
    assert_response :success
    assert_select "form[action=?]", post_warning_path(@post)
    assert_select "textarea[name=reason][required][maxlength='1000']"
    assert_includes response.body, "First post &lt;unsafe&gt;"
    revision = css_select("input[name=revision]").first["value"]
    assert_difference %w[Report.count ReportResolution.count ReportEvidence.count ReportEvent.count ModerationEvent.count], 1 do
      2.times do
        submit(revision: revision, author_id: @owner.id, reporter_id: @peer.id, forum_id: 0)
        assert_redirected_to post_path(@post)
      end
    end
    report = Report.sole
    assert_equal @mod, report.reporter
    assert_equal @mod, report.resolution.resolver
    assert_equal @author, report.author
    assert_equal @forum, report.forum
    assert report.closed?
    assert_equal "harassment", report.category
    assert_equal @post.body, report.evidence.body
    refute_includes report.evidence.body_before_type_cast, @post.body
    assert_equal @message, report.resolution.reason
    refute_includes report.resolution.reason_before_type_cast, @message
    assert_equal "resolve", report.events.sole.kind
    assert_equal "warn_member", ModerationEvent.sole.action
    assert_equal @post.id, ModerationEvent.sole.target_id
    refute_includes ModerationEvent.sole.reason, @message
    assert_equal 1, Report.unread_warnings_for(@author).count
    assert_equal Set[@post.id], PostWarning.warned_ids(@topic.posts, @forum)
    assert_empty Report.reviewable_by(@mod)
    assert_equal @post, Post.visible_to(nil).find(@post.id)
    assert @author.reload.login_allowed?
    get new_post_warning_path(@post)
    assert_select "textarea[name=reason]", count: 0

    member = open_session
    member.sign_in @author
    member.get reports_path
    member.assert_includes member.response.body, "Please avoid &lt;personal&gt; comments."
    member.refute_includes member.response.body, @mod.name
    member.post appeal_report_path(report), params: { appeal_statement: "Please reconsider." }
    assert report.reload.pending_appeal?
    patch claim_moderation_report_path(report)
    assert_response :not_found
    peer = open_session
    peer.sign_in @peer
    peer.patch claim_moderation_report_path(report)
    peer.patch review_moderation_report_path(report), params: { outcome: "overturned", review_reason: "No rule broken." }
    assert_equal @peer, report.reload.appeal.reviewer
    member.get reports_path
    member.assert_includes member.response.body, "Warning withdrawn"
    assert_equal 1, Report.unread_warnings_for(@author).count
    assert_no_difference "Report.count" do
      peer.post post_warning_path(@post), params: { revision: revision, reason: "Duplicate" }
    end
  end

  test "owner can warn a moderator but nobody can target themselves" do
    sign_in @owner
    @post = @topic.posts.create!(member: @mod, body: "A moderator message")
    assert PostWarning.allowed?(@owner, @post)
    submit
    assert_equal @mod, Report.sole.author
    @post = @topic.posts.create!(member: @owner, body: "An owner message")
    refute PostWarning.allowed?(@owner, @post)
    submit
    assert_response :forbidden
    assert_equal 1, Report.count
  end

  test "guests, ordinary members and out-of-scope moderators cannot issue warnings" do
    get new_post_warning_path(@post)
    assert_redirected_to new_session_path
    submit
    assert_redirected_to new_session_path
    visitor = open_session
    visitor.sign_in create_member(name: "Briar")
    visitor.post post_warning_path(@post), params: { reason: @message, revision: PostWarning.revision(@post) }
    visitor.assert_response :forbidden
    sign_in @mod
    [@peer, @owner, @mod].each do |target|
      @post = @topic.posts.create!(member: target, body: "Staff post")
      refute PostWarning.allowed?(@mod, @post)
      get new_post_warning_path(@post)
      assert_response :forbidden
      submit
      assert_response :forbidden
    end
    @topic.update!(pinned: true, board_pin: true)
    @post = @topic.posts.first
    submit
    assert_response :forbidden
    elsewhere = @forum.category.forums.create!(name: "Elsewhere")
    @topic.update!(forum: elsewhere, board_pin: false)
    submit
    assert_response :forbidden
    assert_empty Report.all
  end

  test "membership loss, changed authority, post movement, edits and hidden evidence invalidate confirmation" do
    sign_in @mod
    revision = PostWarning.revision(@post)
    assert_no_difference %w[Report.count ReportEvidence.count ReportResolution.count] do
      @team.members << @author
      submit(revision: revision)
      assert_response :forbidden
      @team.memberships.find_by!(member: @author).destroy!
      destination = @forum.category.forums.create!(name: "Subforum", parent: @forum)
      @topic.update!(forum: destination)
      submit(revision: revision)
      assert_redirected_to post_path(@post)
      @topic.update!(forum: @forum)
      @post.update!(body: "Replacement", revision_number: 1)
      submit(revision: revision)
      assert_redirected_to post_path(@post)
      @team.memberships.find_by!(member: @mod).destroy!
      submit
      assert_response :forbidden
      PostRemoval.change!(@post, actor: @owner, revision: PostRemoval.revision(@post), restore: false, reason: "Hide")
      submit
      assert_response :not_found
    end
  end

  test "a recipient must still be able to read and appeal in the original forum" do
    sign_in @owner
    revision = PostWarning.revision(@post)
    @forum.update!(access_mode: "groups")
    assert_no_difference "Report.count" do
      get new_post_warning_path(@post)
      assert_response :forbidden
      submit(revision: revision)
      assert_response :forbidden
    end
  end

  test "invalid reason or category rolls back the report and leaves earlier reports open" do
    sign_in @mod
    existing = Report.submit!(@mod, @post.id, category: "other", details: "Earlier concern", revision: 0)
    assert_no_difference %w[Report.count ReportEvidence.count ReportResolution.count ModerationEvent.count] do
      [{ reason: "" }, { reason: " " }, { reason: "x" * 1001 }, { reason: { raw: "unknown" } },
        { category: "invalid" }].each do |fields|
        submit(**fields)
        assert_response :unprocessable_content
      end
    end
    submit
    assert_equal 1, Report.warnings_for(@author).count
    refute existing.reload.closed?
  end

  private

  def submit(**overrides)
    post post_warning_path(@post), params: { category: "harassment", reason: @message,
      revision: PostWarning.revision(@post) }.merge(overrides)
  end
end
