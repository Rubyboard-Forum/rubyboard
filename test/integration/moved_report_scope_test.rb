require "test_helper"

class MovedReportScopeTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reporter = create_member(name: "Reader")
    @author = create_member(name: "Writer")
    @source_reviewer = create_member(name: "Steward")
    @peer = create_member(name: "Peer")
    @destination_reviewer = create_member(name: "Guide")
    category = Category.create!(name: "Club")
    @origin = category.forums.create!(name: "Origin workshop", access_mode: "groups")
    @destination = category.forums.create!(name: "Destination archive", access_mode: "groups")
    @origin_members = grant_group(@origin, "Origin readers", [@author, @reporter])
    @destination_members = grant_group(@destination, "Destination readers", [])
    @origin_staff = grant_group(@origin, "Origin team", [@source_reviewer, @peer], moderate: true)
    grant_group(@destination, "Destination team", [@destination_reviewer], moderate: true)
    @topic = @origin.start_topic(@author, "Original discussion", "Original body", markup: "plain")
    @post = @topic.posts.sole
  end

  test "an actual owner move keeps the earlier independent case and permits a separate destination report" do
    sign_in(@reporter)
    assert_difference "Report.count" do
      submit_report
      assert_redirected_to reports_path
    end
    earlier = Report.sole
    assert_no_difference "Report.count" do
      submit_report
      assert_equal "You already have an open report for this post in this forum.", flash[:alert]
    end
    earlier.claim!(@source_reviewer)

    owner = open_session
    owner.sign_in(@owner)
    owner.post topic_transfer_path(@topic), params: { operation: "move", forum_id: @destination.id,
      confirm: "1", reason: "Move this discussion", revision: TopicTransfer.revision(@topic.reload) }
    owner.assert_redirected_to topic_path(@topic)
    assert_equal @destination, @topic.reload.forum
    move_event = ModerationEvent.find_by!(action: "move_topic")
    assert_equal [@origin.id, @destination.id], [move_event.forum_id, move_event.related_forum_id]

    [@author, @reporter].each do |member|
      Membership.find_by!(group: @origin_members, member: member).destroy!
      @destination_members.members << member
    end
    @post.reload.revise!(@author, "Destination body", revision: @post.revision_number, markup: "plain")
    @post.reload

    get reports_path
    assert_response :ok
    assert_not_includes response.body, "Report ##{earlier.id}"
    assert_not_includes response.body, @origin.name
    assert_difference "Report.count" do
      submit_report
      assert_redirected_to reports_path
    end
    latest = Report.where(forum: @destination).sole
    assert_equal @reporter, latest.reporter
    assert_equal @post.id, latest.post_id
    assert_equal "Original body", earlier.evidence.body
    assert_equal "Destination body", latest.evidence.body
    assert_no_difference "Report.count" do
      submit_report
      assert_equal "You already have an open report for this post in this forum.", flash[:alert]
    end
    get reports_path
    assert_includes response.body, "Report ##{latest.id}"
    assert_not_includes response.body, "Report ##{earlier.id}"

    original = open_session
    original.sign_in(@source_reviewer)
    original.get moderation_reports_path(queue: "available")
    original.assert_select "a[href=?]", moderation_report_path(earlier, queue: "available")
    original.assert_select "a[href=?]", moderation_report_path(latest, queue: "available"), count: 0
    original.get moderation_report_path(earlier)
    original.assert_response :ok
    original.assert_includes original.response.body, "Original body"
    original.assert_not_includes original.response.body, "Destination body"
    original.assert_not_includes original.response.body, @destination.name
    original.assert_select "a[href=?]", post_path(@post), count: 0
    original.assert_select "option[value=warning]", count: 0
    original.assert_includes original.response.body, "A warning is unavailable for this member in the original forum."
    original.get moderation_report_path(latest)
    original.assert_response :not_found

    destination = open_session
    destination.sign_in(@destination_reviewer)
    destination.get moderation_reports_path(queue: "available")
    destination.assert_select "a[href=?]", moderation_report_path(latest, queue: "available")
    destination.assert_select "a[href=?]", moderation_report_path(earlier, queue: "available"), count: 0
    destination.get moderation_report_path(earlier)
    destination.assert_response :not_found
    destination.get moderation_report_path(latest)
    destination.assert_response :ok
    destination.assert_includes destination.response.body, "Destination body"
    destination.assert_not_includes destination.response.body, @origin.name

    [@source_reviewer, @destination_reviewer].each do |member|
      refute ModerationEvent.visible_to(member).exists?(move_event.id)
    end
    assert ModerationEvent.visible_to(@owner).exists?(move_event.id)
    assert_equal [earlier.id], Report.actionable_reports_for(@source_reviewer).ids
    assert_equal [latest.id], Report.actionable_reports_for(@destination_reviewer).ids
    assert_equal [latest.id], Report.reported_by(@reporter).ids
  end

  test "warning eligibility changes after original membership revocation and restores when the author can appeal" do
    @source_reviewer.update!(locale: "es-ES")
    report = new_report(@post)
    report.claim!(@source_reviewer)
    sign_in(@source_reviewer)
    get moderation_report_path(report)
    assert_select "option[value=warning]"
    revoke = Membership.find_by!(member: @author, group: @origin_members)
    revoke.destroy!

    assert_no_difference %w[ReportResolution.count ReportEvent.count] do
      patch resolve_moderation_report_path(report), params: { disposition: "warning", resolution_reason: "Revisa las reglas" }
      assert_redirected_to moderation_report_path(report)
    end
    follow_redirect!
    assert_select "option[value=warning]", count: 0
    assert_select "option[value=handled]"
    assert_select "option[value=dismissed]"
    assert_includes response.body, "No puedes emitir una advertencia a este miembro en el foro original."
    refute report.reload.closed?
    assert_equal @source_reviewer, report.assignee

    @origin_members.members << @author
    get moderation_report_path(report)
    assert_select "option[value=warning]"
    patch resolve_moderation_report_path(report), params: { disposition: "warning", resolution_reason: "Revisa las reglas" }
    assert_redirected_to moderation_report_path(report)
    assert report.reload.resolution.warning?
    recipient = open_session
    recipient.sign_in(@author)
    recipient.get reports_path
    recipient.assert_response :ok
    recipient.assert_includes recipient.response.body, "Revisa las reglas"
    recipient.post appeal_report_path(report), params: { appeal_statement: "Please review" }
    assert report.reload.pending_appeal?
  end

  test "independent reviewers can conclude reports about peers and owners without issuing a warning" do
    sign_in(@source_reviewer)
    [@peer, @owner].each do |protected_member|
      post = @topic.posts.create!(member: protected_member, body: "Protected participant post")
      report = new_report(post)
      assert_includes Report.reviewable_by(@source_reviewer), report
      report.claim!(@source_reviewer)
      get moderation_report_path(report)
      assert_response :ok
      assert_select "option[value=warning]", count: 0
      assert_select "option[value=handled]"
      assert_no_difference %w[ReportResolution.count ReportEvent.count] do
        patch resolve_moderation_report_path(report), params: { disposition: "warning", resolution_reason: "Reviewed" }
        assert_redirected_to moderation_report_path(report)
      end
      patch resolve_moderation_report_path(report), params: { disposition: "handled", resolution_reason: "Reviewed independently" }
      assert report.reload.closed?
      assert_equal "handled", report.resolution.disposition
      assert_empty Report.warnings_for(protected_member)
    end

    # Existing direct-warning owner authority also applies to case decisions.
    other_owner = create_member(name: "AnotherHost", role: "owner")
    owner_post = @topic.posts.create!(member: other_owner, body: "Owner message")
    owner_report = new_report(owner_post)
    owner_report.claim!(@owner)
    owner_report.resolve!(@owner, disposition: "warning", reason: "Remember the rules")
    assert owner_report.reload.resolution.warning?
  end

  test "unavailable accounts cannot be warned but their cases remain independently resolvable" do
    sign_in(@owner)
    %w[suspended closed].each do |state|
      writer = create_member(name: state.capitalize)
      @origin_members.members << writer
      post = @topic.posts.create!(member: writer, body: "Reported contribution")
      report = new_report(post)
      report.claim!(@owner)
      if state == "suspended"
        writer.update!(suspended_at: Time.current)
      else
        AccountClosure.reapply!(writer, confirmation: writer.name)
      end
      get moderation_report_path(report)
      assert_select "option[value=warning]", count: 0
      assert_no_difference %w[ReportResolution.count ReportEvent.count] do
        patch resolve_moderation_report_path(report), params: { disposition: "warning", resolution_reason: "Unavailable" }
        assert_redirected_to moderation_report_path(report)
      end
      patch resolve_moderation_report_path(report), params: { disposition: "dismissed", resolution_reason: "Case reviewed" }
      assert_equal "dismissed", report.reload.resolution.disposition
    end
  end

  test "a board-wide announcement can be reported but only an owner can issue a warning while it remains in that forum" do
    @topic.update!(pinned: true, board_pin: true)
    report = new_report(@post)
    report.claim!(@source_reviewer)
    sign_in(@source_reviewer)
    get moderation_report_path(report)
    assert_select "option[value=warning]", count: 0
    assert_raises(Report::Conflict) { report.resolve!(@source_reviewer, disposition: "warning", reason: "Reviewed") }
    assert_nil report.reload.resolution
    report.claim!(@owner)
    report.resolve!(@owner, disposition: "warning", reason: "Owner reviewed")
    assert report.reload.resolution.warning?
  end

  private

  def grant_group(forum, name, members, moderate: false)
    Group.create!(name: name).tap do |group|
      group.members << members
      forum.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true,
        can_reply: true, can_create_topic: true, can_edit: true, can_moderate: moderate)
    end
  end

  def submit_report
    post post_reports_path(@post), params: { category: "spam", report_details: "A private observation", post_revision: @post.revision_number }
  end

  def new_report(post)
    Report.submit!(@reporter, post.id, category: "spam", details: "Review this contribution", revision: post.revision_number)
  end
end
