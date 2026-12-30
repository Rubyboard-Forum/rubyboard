require "test_helper"

class ModerationAvailableReportsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Steward")
    @peer = create_member(name: "Guide")
    @author = create_member(name: "Writer")
    @reporter = create_member(name: "Reporter")
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Workshop", access_mode: "public")
    @second_forum = category.forums.create!(name: "Garden", access_mode: "public")
    @private_forum = category.forums.create!(name: "Staff archive", access_mode: "staff")
    @group = moderates(@forum)
    @second_group = moderates(@second_forum)
    @topic = @forum.start_topic(@author, "Workshop notes", "Public discussion")
    @second_topic = @second_forum.start_topic(@author, "Garden notes", "Public discussion")
    @private_topic = @private_forum.start_topic(@author, "Private notes", "Restricted discussion")
  end

  test "available reports and their waiting age agree with the assignee and current forum permissions" do
    busy = report_at(10.days.ago, assignee: @peer)
    busy_elsewhere = report_at(9.days.ago, topic: @second_topic, assignee: @peer)
    available = report_at(4.days.ago)
    own = report_at(2.days.ago, assignee: @moderator)
    private_report = report_at(28.days.ago, topic: @private_topic)
    own_report = report_at(35.days.ago, reporter: @moderator)
    own_post = report_at(40.days.ago, author: @moderator)
    closed = report_at(25.days.ago, assignee: @peer)
    closed.resolve!(@peer, disposition: "dismissed", reason: "Reviewed")
    appeal = report_at(32.days.ago, assignee: @peer)
    appeal.resolve!(@peer, disposition: "warning", reason: "Reviewed")
    appeal.appeal_warning!(@author, "Please review")

    get available_path
    assert_redirected_to new_session_path
    sign_in(@author)
    get available_path
    assert_response :forbidden
    delete session_path
    sign_in(@moderator)

    get moderation_center_path
    assert_response :success
    assert_age moderation_reports_path, 4, busy.created_at
    assert_age available_path, 2, available.created_at
    assert_select ".mod-tool a[href=?]", available_path, text: "Reports available to me"

    get available_path(sort: "oldest")
    assert_response :ok
    assert_select "h2.bar", "Available to me"
    assert_select "a[aria-current='page']", "Available to me"
    assert_select ".panel .pad strong", "2 open reports"
    assert_equal [available.id, own.id], listed_report_ids
    assert_includes response.body, "Open reports assigned to you or ready for you to claim."
    assert_equal available.created_at.to_i, Time.iso8601(css_select(".panel > .pad time").first["datetime"]).to_i
    assert_select "a[href=?]", moderation_report_path(private_report, queue: "available", sort: "oldest"), count: 0

    get moderation_reports_path
    assert_equal [own.id, available.id, busy_elsewhere.id, busy.id], listed_report_ids
    get moderation_reports_path(queue: "actionable")
    assert_equal [appeal.id], listed_report_ids

    # Another active moderator's assignment remains protected.
    patch claim_moderation_report_path(busy, queue: "available", sort: "oldest")
    assert_redirected_to moderation_report_path(busy, queue: "available", sort: "oldest")
    assert_equal @peer, busy.reload.assignee

    Membership.find_by!(member: @peer, group: @group).destroy!
    get moderation_center_path
    assert_age available_path, 3, busy.created_at
    get available_path(sort: "oldest")
    assert_equal [busy.id, available.id, own.id], listed_report_ids
    get moderation_report_path(busy, queue: "available", sort: "oldest")
    assert_select "form[action=?]", claim_moderation_report_path(busy, queue: "available", sort: "oldest")
    patch claim_moderation_report_path(busy, queue: "available", sort: "oldest")
    assert_equal @moderator, busy.reload.assignee
    assert_equal @peer, busy_elsewhere.reload.assignee

    # A queue choice cannot extend viewing or action rights.
    get moderation_report_path(private_report, queue: "available")
    assert_response :not_found
    [own_report, own_post].each do |report|
      patch claim_moderation_report_path(report, queue: "available")
      assert_response :not_found
    end
    Membership.find_by!(member: @moderator, group: @group).destroy!
    get available_path
    assert_empty listed_report_ids
    assert_select ".panel .pad strong", "0 open reports"
    assert_select ".panel > .pad time", count: 0
    patch claim_moderation_report_path(available, queue: "available")
    assert_response :not_found
    assert_nil available.reload.assignee
  end

  test "an owner can review other staff assignments but not reports involving the owner" do
    busy = report_at(10.days.ago, assignee: @peer)
    own = report_at(3.days.ago, assignee: @owner)
    private_report = report_at(5.days.ago, topic: @private_topic)
    own_report = report_at(25.days.ago, reporter: @owner)
    own_post = report_at(30.days.ago, author: @owner)
    sign_in(@owner)
    get moderation_center_path
    assert_response :ok
    assert_age moderation_reports_path, 3, busy.created_at
    assert_age available_path, 3, busy.created_at
    get available_path(sort: "oldest")
    assert_equal [busy.id, private_report.id, own.id], listed_report_ids
    assert_includes response.body, "including cases you can take over from another moderator"
    [own_report, own_post].each do |report|
      get moderation_report_path(report, queue: "available")
      assert_response :not_found
    end
    patch claim_moderation_report_path(busy, queue: "available")
    assert_redirected_to moderation_report_path(busy, queue: "available")
    assert_equal @owner, busy.reload.assignee
  end

  test "available sorting and page context survive claim note release removal and case closure" do
    base = 5.days.ago.change(usec: 0)
    reports = 26.times.map { |i| report_at(base + (i / 2).hours) }
    3.times { report_at(30.days.ago, assignee: @peer) }
    target = reports.last
    filters = { queue: "available", sort: "oldest", page: 2 }

    sign_in(@moderator)
    get available_path
    assert_equal reports.reverse.first(25).map(&:id), listed_report_ids
    assert_select "[aria-label='Sort cases'] a[aria-current='true']", "Newest first"
    get available_path(sort: "oldest")
    assert_equal reports.first(25).map(&:id), listed_report_ids
    assert_select "a[href=?]", moderation_reports_path(**filters), text: "Next"
    get moderation_reports_path(**filters)
    assert_equal [target.id], listed_report_ids
    uri = moderation_report_path(target, **filters)
    get uri
    assert_select "a[href=?]", moderation_reports_path(**filters), text: "Moderation queue"
    assert_select "form[action=?]", claim_moderation_report_path(target, **filters)
    patch claim_moderation_report_path(target, **filters)
    assert_redirected_to uri
    follow_redirect!
    assert_select "form[action=?]", note_moderation_report_path(target, **filters)
    assert_select "form[action=?]", release_moderation_report_path(target, **filters)
    assert_select "a[href=?]", new_post_removal_path(target.post_id, report_id: target.id, **filters)
    get new_post_removal_path(target.post_id, report_id: target.id, **filters)
    assert_response :ok
    assert_select "a[href=?]", uri
    post note_moderation_report_path(target, **filters), params: { staff_note: "Private review note" }
    assert_redirected_to uri
    patch release_moderation_report_path(target, **filters)
    assert_redirected_to uri
    patch claim_moderation_report_path(target, **filters)
    assert_redirected_to uri
    patch resolve_moderation_report_path(target, **filters), params: { disposition: "dismissed", resolution_reason: "Reviewed" }
    assert_redirected_to uri
    follow_redirect!
    assert_select "a[href=?]", moderation_reports_path(**filters), text: "Moderation queue"
    get moderation_reports_path(**filters)
    assert_equal reports.first(25).map(&:id), listed_report_ids
    assert_select "[aria-label='Sort cases'] a[aria-current='true']", "Oldest first"
    assert_select ".panel .pad strong", "25 open reports"
    assert_select ".pages", count: 0
  end

  test "Spanish moderator sees localized available links, scoped totals, dates and empty state" do
    @moderator.update!(locale: "es-ES", time_zone: "Europe/Madrid")
    waiting = report_at(3.days.ago)
    report_at(9.days.ago, assignee: @peer)
    sign_in(@moderator)
    get moderation_center_path
    assert_response :ok
    row = queue_row(available_path)
    assert_includes row.text, "Denuncias que puedo revisar"
    assert_includes row.text, "En espera desde hace más tiempo:"
    assert_equal "1", row.at_css(".mod-count").text
    assert_equal waiting.created_at.to_i, Time.iso8601(row.at_css("time")["datetime"]).to_i
    get available_path(sort: "oldest")
    assert_select "h2.bar", "Disponibles para mí"
    assert_select "a[aria-current='page']", "Disponibles para mí"
    assert_select ".panel .pad strong", "1 denuncia abierta"
    assert_includes response.body, "Denuncias abiertas asignadas a ti o que puedes asumir."
    assert_select "[aria-label='Ordenar casos'] a[aria-current='true']", "Más antiguos primero"
    assert_select ".translation_missing", count: 0
    waiting.claim!(@peer)
    get available_path
    assert_select ".panel .pad strong", "0 denuncias abiertas"
    assert_select ".panel > .pad time", count: 0
    assert_includes response.body, "No hay casos en esta cola."
  end

  private

  def moderates(forum)
    Group.create!(name: "#{forum.name} stewards").tap do |group|
      group.members << [@moderator, @peer]
      forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    end
  end

  def report_at(time, topic: @topic, reporter: @reporter, author: @author, assignee: nil)
    post = topic.posts.create!(member: author, body: "Reported post")
    Report.create!(post_id: post.id, author: author, reporter: reporter, forum: topic.forum, category: "spam",
      created_at: time).tap { |report| report.claim!(assignee) if assignee }
  end

  def available_path(**filters)
    moderation_reports_path(queue: "available", **filters)
  end

  def queue_row(path)
    css_select(".mod-tool").find { |row| row.css("a").any? { |a| a["href"] == path } }
  end

  def assert_age(path, count, date)
    row = queue_row(path)
    assert row, "Missing queue #{path}"
    assert_equal count.to_s, row.at_css(".mod-count").text
    assert_equal date.to_i, Time.iso8601(row.at_css("time")["datetime"]).to_i
  end

  def listed_report_ids
    css_select(".panel .row a").map { |link| Integer(URI.parse(link["href"]).path.split("/").last) }
  end
end
