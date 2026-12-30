require "test_helper"

class ReportsTest < ActionDispatch::IntegrationTest
  setup do
    @reporter = create_member(name: "Willow")
    @author = create_member(name: "Marsh")
    @mod = create_member(name: "April")
    @peer = create_member(name: "Hazel")
    @forum = Category.create!(name: "Club").forums.create!(name: "Watch", access_mode: "public")
    @team = Group.create!(name: "Review team")
    @team.members << [@mod, @peer]
    @forum.forum_grants.create!(audience: "group", group: @team, can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@author, "Before changes", "Original post <hot>")
    @post = @topic.posts.sole
  end

  test "a member reports a readable post once with encrypted evidence and details" do
    get new_post_report_path(@post)
    assert_redirected_to new_session_path
    sign_in(@reporter)
    get new_post_report_path(@post)
    assert_response :success
    assert_select "input[name=post_revision][value='0']"
    assert_no_difference "Report.count" do
      submit(category: "other", report_details: " ")
      assert_response :unprocessable_content
      submit(post_revision: "99")
      assert_response :see_other
    end
    assert_difference ["Report.count", "ReportEvidence.count"], 1 do
      submit(reporter_id: @author.id, author_id: @reporter.id, assignee_id: @peer.id)
    end
    report = Report.sole
    assert_equal @reporter, report.reporter
    assert_equal @author, report.author
    assert_nil report.assignee
    assert_equal @post.body, report.evidence.body
    assert_equal @topic.title, report.evidence.title
    assert_equal "Private concern", report.details
    refute_includes report.details_before_type_cast, "Private concern"
    refute_includes report.evidence.body_before_type_cast, "Original post"
    refute_includes report.evidence.title_before_type_cast, "Before changes"
    assert_no_difference "Report.count" do
      submit
      assert_redirected_to reports_path
    end
    get reports_path
    assert_response :success
    assert_includes response.body, "Awaiting review"
    assert_not_includes response.body, "Private concern"
    get moderation_reports_path
    assert_response :forbidden
  end

  test "a moderator claims the case, adds a private note, and sends a warning" do
    report = make_report
    sign_in(@mod)
    get moderation_reports_path
    assert_select "a[href=?]", moderation_report_path(report)
    get moderation_report_path(report)
    assert_response :success
    assert_select "a[href=?]", new_post_removal_path(@post, report_id: report.id)
    assert_includes response.body, "Private concern"
    assert_includes response.body, "Original post &lt;hot&gt;"
    patch claim_moderation_report_path(report)
    assert_redirected_to moderation_report_path(report)
    assert_equal @mod, report.reload.assignee
    assert_raises(Report::Conflict) { report.claim!(@peer) }
    post note_moderation_report_path(report), params: { staff_note: "Confidential review" }
    assert_equal "Confidential review", report.events.last.staff_note
    refute_includes report.events.last.staff_note_before_type_cast, "Confidential review"
    patch resolve_moderation_report_path(report), params: { disposition: "warning", resolution_reason: "" }
    refute report.reload.closed?
    patch resolve_moderation_report_path(report), params: { disposition: "warning", resolution_reason: "Be courteous." }
    assert report.reload.closed?
    assert_equal @mod, report.resolution.resolver
    refute_includes report.resolution.reason_before_type_cast, "Be courteous."
    assert_equal ["claim", "note", "resolve"], report.events.order(:id).pluck(:kind)
    get moderation_reports_path(queue: "closed")
    assert_select "a[href=?]", moderation_report_path(report, queue: "closed")
    get moderation_report_path(report)
    assert_includes response.body, "Confidential review"
    assert_includes response.body, "Be courteous."
    assert_raises(Report::Conflict) { report.claim!(@peer) }
    assert_equal 1, Report.unread_warnings_for(@author).count
    assert_equal 0, Report.unread_warnings_for(@reporter).count
  end

  test "warning subject receives the reason and can submit only one appeal without learning reporter or staff material" do
    report = warn_author
    sign_in(@author)
    get reports_path
    assert_response :success
    assert_includes response.body, "Be courteous."
    [@reporter.name, @mod.name, "Original post", "Private concern", "Confidential review"].each do |private_value|
      assert_not_includes response.body, private_value
    end
    patch read_report_path(report)
    assert_empty Report.unread_warnings_for(@author)
    assert_difference "ReportAppeal.count", 1 do
      2.times { post appeal_report_path(report), params: { appeal_statement: "Please reconsider" } }
    end
    assert report.reload.pending_appeal?
    refute_includes report.appeal.statement_before_type_cast, "Please reconsider"
    assert_raises(ForumWrite::Forbidden) { report.claim!(@mod) }
    assert_raises(Report::Conflict) { report.review!(@peer, outcome: "overturned", reason: "Missed a detail.") }
    report.claim!(@peer)
    report.review!(@peer, outcome: "overturned", reason: "Missed a detail.")
    assert_equal 1, Report.unread_warnings_for(@author).count
    get reports_path
    assert_includes response.body, "Warning withdrawn"
    assert_includes response.body, "Missed a detail."
    assert_not_includes response.body, "Confidential review"
    assert_select "textarea[name=appeal_statement]", count: 0
  end

  test "appeals are decided by another authorized reviewer" do
    report = warn_author
    report.appeal_warning!(@author, "I did not see the rule.")
    sign_in(@peer)
    get moderation_reports_path(queue: "appeals")
    assert_select "a[href=?]", moderation_report_path(report, queue: "appeals")
    patch claim_moderation_report_path(report)
    get moderation_report_path(report)
    assert_select "textarea[name=review_reason]"
    assert_includes response.body, "I did not see the rule."
    patch review_moderation_report_path(report), params: { outcome: "invalid", review_reason: "x" }
    assert report.reload.pending_appeal?
    patch review_moderation_report_path(report), params: { outcome: "upheld", review_reason: "See the pinned rules." }
    assert_equal @peer, report.reload.appeal.reviewer
    assert_equal "upheld", report.appeal.outcome
    refute_includes report.appeal.review_reason_before_type_cast, "See the pinned rules."
    get moderation_reports_path(queue: "appeals")
    assert_select "a[href=?]", moderation_report_path(report, queue: "appeals"), count: 0
  end

  test "self reports and conflicts of interest are forbidden even for moderators" do
    report = warn_author
    @team.members << [@author, @reporter]
    sign_in(@author)
    get new_post_report_path(@post)
    assert_response :forbidden
    submit
    assert_response :forbidden
    get moderation_report_path(report)
    assert_response :not_found
    get moderation_reports_path(queue: "closed")
    assert_select "a[href=?]", moderation_report_path(report, queue: "closed"), count: 0
    assert_empty Report.reviewable_by(@reporter)
    assert_raises(ActiveRecord::RecordNotFound) { report.appeal_warning!(@reporter, "Not mine") }
  end

  test "revoked access cannot use stale case permissions or report links" do
    report = make_report
    report.claim!(@mod)
    sign_in(@mod)
    get moderation_report_path(report)
    assert_response :success
    @team.memberships.find_by!(member: @mod).destroy!
    assert_raises(ForumWrite::Forbidden) { report.add_note!(@mod, "stale") }
    patch resolve_moderation_report_path(report), params: { disposition: "warning", resolution_reason: "Denied" }
    assert_response :forbidden
    assert_nil report.reload.resolution
    report.claim!(@peer)
    assert_equal @peer, report.reload.assignee
    report.release!(@peer)
    assert_nil report.reload.assignee
    @forum.update!(access_mode: "staff")
    assert_empty Report.reported_by(@reporter)
    assert_empty Report.reviewable_by(@peer)
    get new_post_report_path(@post)
    assert_response :not_found
    submit
    assert_response :not_found
  end

  test "a move never reveals the destination or current post contents to the original reviewer" do
    report = make_report
    destination = @forum.category.forums.create!(name: "Hidden place", access_mode: "staff")
    @topic.update!(forum: destination, title: "Hidden title")
    @post.update!(body: "Hidden replacement")
    sign_in(@mod)
    get moderation_report_path(report)
    assert_response :success
    assert_includes response.body, "Original post"
    assert_select "a[href=?]", post_path(@post), count: 0
    assert_select "a[href^=?]", new_post_removal_path(@post), count: 0
    ["Hidden place", "Hidden title", "Hidden replacement"].each { |text| assert_not_includes response.body, text }
  end

  test "hiding the source keeps the snapshot and exposes restore only to reviewers" do
    report = make_report
    PostRemoval.change!(@post, actor: @mod, reason: "Hidden", revision: PostRemoval.revision(@post.reload), restore: false)
    sign_in(@mod)
    get moderation_report_path(report)
    assert_response :success
    assert_select "a[href=?]", edit_post_removal_path(@post, report_id: report.id)
    assert_select "a[href=?]", post_path(@post), count: 0
    assert_includes response.body, "Original post"
    get new_post_report_path(@post)
    assert_response :not_found
    submit
    assert_response :not_found
  end

  test "snapshot survives deletion and expires before cleanup" do
    report = make_report
    @post.destroy!
    sign_in(@mod)
    get moderation_report_path(report)
    assert_includes response.body, "Original post"
    travel 91.days do
      sign_in(@mod)
      get moderation_report_path(report)
      assert_not_includes response.body, "Original post"
      assert_includes response.body, "snapshot has expired"
      assert_equal 1, ReportEvidence.purge_expired!
      assert_equal 0, ReportEvidence.purge_expired!
      assert Report.exists?(report.id)
    end
  end

  private

  def submit(**overrides)
    post post_reports_path(@post), params: { category: "spam", report_details: "Private concern", post_revision: 0 }.merge(overrides)
  end

  def make_report
    Report.submit!(@reporter, @post.id, category: "spam", details: "Private concern", revision: 0)
  end

  def warn_author
    report = make_report
    report.claim!(@mod)
    report.add_note!(@mod, "Confidential review")
    report.resolve!(@mod, disposition: "warning", reason: "Be courteous.")
    report
  end
end
