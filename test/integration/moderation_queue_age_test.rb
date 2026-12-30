require "test_helper"

class ModerationQueueAgeTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Reviewer")
    @peer = create_member(name: "Guide")
    @writer = create_member(name: "Writer")
    @reader = create_member(name: "Reader")
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Garden", access_mode: "public")
    @other = category.forums.create!(name: "Private archive", access_mode: "staff")
    @group = Group.create!(name: "Moderators")
    @group.members << [@moderator, @peer]
    @forum.forum_grants.create!(group: @group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@writer, "Club news", "Hello")
    @other_topic = @other.start_topic(@owner, "Private meeting", "Do not disclose")
  end

  test "queue ages use only scoped and actionable cases and disappear when empty" do
    visible = report_at(3.days.ago)
    report_at(1.day.ago)
    report_at(50.days.ago, topic: @other_topic)
    report_at(60.days.ago, reporter: @moderator)
    open_date = visible.created_at
    appeal = appeal_at(report_time: 80.days.ago, appeal_time: 2.days.ago)
    ineligible = appeal_at(report_time: 70.days.ago, appeal_time: 9.days.ago, resolver: @moderator)
    assigned = appeal_at(report_time: 60.days.ago, appeal_time: 8.days.ago)
    assigned.claim!(@peer)
    waiting = hold_at(4.days.ago, @writer, @forum)
    hold_at(21.days.ago, @reader, @other)
    hold_at(31.days.ago, @moderator, @forum)

    sign_in(@moderator)
    get moderation_center_path
    assert_response :success
    assert_age moderation_reports_path, 2, open_date
    assert_age moderation_reports_path(queue: "actionable"), 1, appeal.appeal.created_at
    assert_age post_reviews_path, 1, waiting.created_at
    assert_age forum_bans_path, 0, nil
    assert_select "a[href=?]", message_reports_path, count: 0
    assert_not_includes response.body, @other.name

    appeal.claim!(@moderator)
    appeal.review!(@moderator, outcome: "upheld", reason: "Reviewed")
    get moderation_center_path
    assert_age moderation_reports_path(queue: "actionable"), 0, nil
    assert Report.pending_appeals.exists?(ineligible.id)
    assert Report.pending_appeals.exists?(assigned.id)
  end

  test "owner-only report age excludes expired and conflicted mailbox reports" do
    create_member(name: "SecondHost", role: "owner")
    report = message_report_at(4.days.ago)
    message_report_at(2.days.ago)
    message_report_at(91.days.ago)
    message_report_at(80.days.ago, sender: @owner)
    conflict = message_report_at(70.days.ago)
    MessageReportConflict.create!(member: @owner, message_report: conflict)
    sign_in(@owner)
    get moderation_center_path
    assert_response :success
    assert_age message_reports_path, 2, report.created_at
  end

  test "open report sorting uses timestamps, stable ties and keeps selection on next page" do
    base = 10.days.ago.change(usec: 0)
    reports = 26.times.map { |i| report_at(base - (i / 2).hours) }
    ascending = reports.sort_by { |report| [report.created_at, report.id] }
    report_at(90.days.ago, topic: @other_topic)
    report_at(100.days.ago, reporter: @moderator)
    sign_in(@moderator)

    get moderation_reports_path
    assert_response :success
    assert_equal ascending.reverse.first(25).map(&:id), listed_report_ids
    assert_select "[aria-label='Sort cases'] a[aria-current='true']", "Newest first"

    get moderation_reports_path(queue: "open", sort: "oldest")
    assert_response :success
    assert_equal ascending.first(25).map(&:id), listed_report_ids
    assert_select "[aria-label='Sort cases'] a[aria-current='true']", "Oldest first"
    next_page = css_select(".pages a").find { |a| a.text == "Next" }
    assert_includes next_page["href"], "sort=oldest"
    get next_page["href"]
    assert_equal [ascending.last.id], listed_report_ids
    assert_select "[aria-label='Sort cases'] a[aria-current='true']", "Oldest first"
    get moderation_reports_path(queue: "open", sort: "invalid")
    assert_equal ascending.reverse.first(25).map(&:id), listed_report_ids
  end

  test "appeals are ordered and dated by the appeal, including read-only appeals" do
    newest = appeal_at(report_time: 90.days.ago, appeal_time: 1.day.ago)
    oldest = appeal_at(report_time: 60.days.ago, appeal_time: 4.days.ago)
    unavailable = appeal_at(report_time: 70.days.ago, appeal_time: 6.days.ago, resolver: @moderator)
    sign_in(@moderator)

    get moderation_reports_path(queue: "actionable")
    assert_response :success
    assert_equal [newest.id, oldest.id], listed_report_ids
    assert_appeal_dates [newest, oldest]
    get moderation_reports_path(queue: "actionable", sort: "oldest")
    assert_response :success
    assert_equal [oldest.id, newest.id], listed_report_ids
    assert_appeal_dates [oldest, newest]
    get moderation_reports_path(queue: "appeals", sort: "oldest")
    assert_response :success
    assert_equal [newest.id, oldest.id, unavailable.id], listed_report_ids
    assert_appeal_dates [newest, oldest, unavailable]
    assert_select "[aria-label='Sort cases']", count: 0
  end

  test "queue controls and timestamps use the member locale" do
    @moderator.update!(locale: "es-ES", time_zone: "Europe/Madrid")
    report = report_at(1.day.ago)
    sign_in(@moderator)
    get moderation_center_path
    assert_response :success
    row = queue_row(moderation_reports_path)
    assert_includes row.text, "En espera desde hace más tiempo:"
    assert_equal report.created_at.to_i, Time.iso8601(row.at_css("time")["datetime"]).to_i
    get moderation_reports_path(queue: "open", sort: "oldest")
    assert_response :success
    assert_select "h1", "Cola de moderación"
    assert_select "[aria-label='Ordenar casos'] a[aria-current='true']", "Más antiguos primero"
  end

  private

  def report_at(time, topic: @topic, reporter: @reader)
    post = topic.posts.create!(member: topic.posts.first.member, body: "Reported post")
    Report.create!(post_id: post.id, author: post.member, reporter: reporter, forum: topic.forum, category: "spam", created_at: time)
  end

  def appeal_at(report_time:, appeal_time:, resolver: @owner)
    report = report_at(report_time)
    report.claim!(resolver)
    report.resolve!(resolver, disposition: "warning", reason: "No spam")
    report.appeal_warning!(@writer, "Please review")
    report.appeal.update_column(:created_at, appeal_time)
    report
  end

  def hold_at(time, member, forum)
    PostReview.hold!(member, forum, Composition.new(member, forum, { body_title: "New", body: "Hello" })).tap do |review|
      review.update_column(:created_at, time)
    end
  end

  def message_report_at(time, sender: @writer)
    message = PrivateMessage.deliver!(sender, @reader.id, body: "Reported message", key: SecureRandom.hex(16))
    MessageReport.submit!(@reader, message.id, "harassment").tap do |report|
      report.update_column(:created_at, time)
    end
  end

  def queue_row(path)
    css_select(".mod-tool").find { |row| row.css("a").any? { |a| a["href"] == path } }
  end

  def assert_age(path, count, date)
    row = queue_row(path)
    assert row, "Missing queue #{path}"
    assert_equal count.to_s, row.at_css(".mod-count").text
    if date
      assert_includes row.text, "Oldest waiting since"
      assert_equal date.to_i, Time.iso8601(row.at_css("time")["datetime"]).to_i
    else
      assert_nil row.at_css("time")
    end
  end

  def listed_report_ids
    css_select(".panel .row a").map { |link| Integer(URI.parse(link["href"]).path.split("/").last) }
  end

  def assert_appeal_dates(reports)
    rows = css_select(".panel .row")
    assert_equal reports.length, rows.length
    rows.zip(reports).each do |row, report|
      assert_includes row.text, "Appeal submitted"
      assert_equal report.appeal.created_at.to_i, Time.iso8601(row.at_css("time")["datetime"]).to_i
    end
  end
end
