require "test_helper"

class ReportFallbackTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Willow")
    @writer = create_member(name: "Birch")
    category = Category.create!(name: "Club")
    @parent = category.forums.create!(name: "District", access_mode: "public")
    @forum = category.forums.create!(name: "Park", parent: @parent, access_mode: "inherit")
    @team = Group.create!(name: "Review team")
    @parent.forum_grants.create!(audience: "group", group: @team, can_view: true, can_read: true, can_moderate: true)
    BoardSetting.current.update!(abuse_contact_email: "safety@example.test")
  end

  test "a post by the sole owner has a fallback before submission and on the open receipt" do
    source = @forum.start_topic(@owner, "Announcement", "Opening time").posts.sole
    @team.members << @reader
    sign_in @reader
    get new_post_report_path(source)
    assert_fallback
    assert_difference "Report.count" do
      post post_reports_path(source), params: { category: "other", report_details: "Private details", post_revision: 0 }
    end
    follow_redirect!
    assert_fallback
    assert_empty ActionMailer::Base.deliveries
    assert_empty Report.reviewable_by(@reader)
    assert_empty Report.reviewable_by(@owner)
    assert_not_includes response.body, "Private details"

    @team.members << @writer
    get reports_path
    assert_select "a[href^='mailto:']", count: 0
    @writer.update!(suspended_at: Time.current)
    get reports_path
    assert_fallback
    @writer.update!(suspended_at: nil)
    @forum.update!(access_mode: "public")
    get reports_path
    assert_fallback
    @forum.update!(access_mode: "staff")
    get reports_path
    assert_not_includes response.body, "Report ##{Report.sole.id}"
    assert_select "a[href^='mailto:']", count: 0
  end

  test "a warning and its pending appeal show the fallback only to the warned member" do
    report = warning
    @team.members << [@reader, @writer]
    sign_in @writer
    get reports_path
    assert_fallback
    assert_difference "ReportAppeal.count" do
      post appeal_report_path(report), params: { appeal_statement: "Please reconsider" }
    end
    follow_redirect!
    assert_fallback
    assert_not_includes response.body, @reader.name
    assert_not_includes response.body, @owner.name
    assert_empty ActionMailer::Base.deliveries
    assert_raises(ForumWrite::Forbidden) { report.claim!(@owner) }
    reporter = open_session
    reporter.sign_in @reader
    reporter.get reports_path
    reporter.assert_not_includes reporter.response.body, "Appeal awaiting review"
    reporter.assert_select "a[href^='mailto:']", count: 0

    reviewer = create_member(name: "Steward")
    @team.members << reviewer
    get reports_path
    assert_select "a[href^='mailto:']", count: 0
    report.claim!(reviewer)
    report.review!(reviewer, outcome: "overturned", reason: "Mistaken identity")
    reviewer.update!(suspended_at: Time.current)
    get reports_path
    assert_includes response.body, "Warning withdrawn"
    assert_select "a[href^='mailto:']", count: 0
  end

  test "the existing alternate channel is localized when no contact is published" do
    BoardSetting.current.update!(abuse_contact_email: "")
    @reader.update!(locale: "es-ES")
    sign_in @reader
    get new_post_report_path(@forum.start_topic(@owner, "News", "Details").posts.sole)
    assert_response :success
    assert_includes response.body, "no hay un revisor independiente"
    assert_includes response.body, "canal de contacto habitual"
    assert_select "a[href^='mailto:']", count: 0
  end

  test "the center counts only actionable appeals and retains the scoped read-only queue" do
    report = warning
    report.appeal_warning!(@writer, "Please reconsider")
    sign_in @owner
    assert_actionable report, 0
    get moderation_reports_path(queue: "appeals")
    assert_select "a[href=?]", moderation_report_path(report, queue: "appeals")
    patch claim_moderation_report_path(report)
    assert_response :forbidden
    delete session_path

    reviewer = create_member(name: "Steward")
    peer = create_member(name: "Guide")
    @team.members << [reviewer, peer]
    sign_in reviewer
    assert_actionable report, 1
    report.claim!(peer)
    assert_actionable report, 0
    assert_equal [report], Report.actionable_appeals_for(peer).to_a
    @team.memberships.find_by!(member: peer).destroy!
    assert_actionable report, 1
    report.claim!(reviewer)
    report.review!(reviewer, outcome: "upheld", reason: "Rule applies")
    assert_actionable report, 0
  end

  private

  def warning
    source = @forum.start_topic(@writer, "Announcement", "Opening time").posts.sole
    report = Report.submit!(@reader, source.id, category: "spam", details: "", revision: 0)
    report.claim!(@owner)
    report.resolve!(@owner, disposition: "warning", reason: "No promotions")
    report
  end

  def assert_fallback
    assert_response :success
    assert_includes response.body, "No independent reviewer"
    assert_select "a[href=?]", "mailto:safety@example.test"
  end

  def assert_actionable(report, count)
    path = moderation_reports_path(queue: "actionable")
    get moderation_center_path
    assert_select ".mod-tool", text: /Appeals you can review/ do
      assert_select "a[href=?]", path
      assert_select ".mod-count", text: count.to_s
    end
    get path
    assert_response :success
    assert_select "a[href=?]", moderation_report_path(report, queue: "actionable"), count: count
  end
end
