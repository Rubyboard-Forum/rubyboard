require "test_helper"

class HistoricalReportsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Reviewer")
    @outside = create_member(name: "Outside")
    @author = imported_member("Writer", 10)
    @reporter = imported_member("Reader", 11)
    @forum = Category.create!(name: "Club").forums.create!(name: "Archive", access_mode: "groups")
    @other = @forum.category.forums.create!(name: "Other", access_mode: "groups")
    @topic = @forum.start_topic(@author, "Summer", "Current public writing")
    @post = @topic.posts.sole
    link("forum", 7, @forum)
    link("topic", 8, @topic)
    link("post", 9, @post)
    grant(@moderator, @forum)
    grant(@outside, @other)
    @origin = SecureRandom.hex(16)
    @path = admin_historical_reports_path("river")
    @preview = admin_preview_historical_reports_path("river")
  end

  test "an owner previews a historical phpBB case and a scoped independent moderator resolves it once" do
    record = phpbb
    get @path
    assert_redirected_to new_session_path
    sign_in(@moderator)
    get @path
    assert_response :forbidden
    post @preview, params: { records: [record.id] }
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    get admin_imported_histories_path("river", kind: "report")
    assert_select "a[href=?]", @path
    get admin_import_audit_path("river")
    assert_select "a[href=?]", @path
    get @path
    assert_response :success
    assert_select "input[name='records[]'][value=?]", record.id.to_s
    refute_includes response.body, "Stale confidential accusation"
    token = preview(record)
    assert_no_difference "Report.count" do
      post @path, params: { approval: token }
      assert_redirected_to @path
    end
    assert_difference ["Report.count", "HistoricalReportReopening.count", "ReportEvidence.count", "ReportEvent.count"], 1 do
      post @path, params: { approval: token, confirmed: "1" }
      assert_response :see_other
    end
    report = Report.sole
    assert_equal [@reporter.id, @author.id, @post.id, @forum.id], report.values_at(:reporter_id, :author_id, :post_id, :forum_id)
    assert report.resolved_at.nil?
    assert_nil report.assignee_id
    assert_nil report.details
    assert_equal "Current public writing", report.evidence.body
    assert_equal @post.revision_number, report.evidence.revision
    assert_in_delta 90.days.from_now.to_i, report.evidence.expires_at.to_i, 5
    assert_equal "reopened", report.events.sole.kind
    assert_equal @owner.id, report.events.sole.actor_id
    assert_empty Alert.all
    assert_empty ActionMailer::Base.deliveries
    assert_empty Sanction.all
    assert_nil @post.reload.removed_at
    assert_equal record.id, report.historical_reopening.imported_history_id
    get @path
    assert_select "article", /Already reopened/
    assert_no_difference "Report.count" do
      post @path, params: { approval: token, confirmed: "1" }
      assert_response :see_other
    end
    delete session_path
    sign_in(@outside)
    get moderation_report_path(report)
    assert_response :not_found
    delete session_path
    sign_in(@moderator)
    get moderation_reports_path
    assert_select "a[href=?]", moderation_report_path(report)
    assert_includes response.body, "Reopened historical report"
    get moderation_report_path(report)
    assert_response :success
    assert_includes response.body, "Current public writing"
    assert_includes response.body, "Original private statements"
    refute_includes response.body, "Stale confidential accusation"
    patch claim_moderation_report_path(report)
    assert_response :see_other
    patch resolve_moderation_report_path(report), params: { disposition: "dismissed", resolution_reason: "Reviewed current post" }
    assert_response :see_other
    assert report.reload.resolved_at?
    assert_equal "dismissed", report.resolution.disposition
    delete session_path
    travel 31.seconds
    sign_in(@owner)
    get @path
    assert_select "article", /Already reopened/
    assert_no_difference "Report.count" do
      post @preview, params: { records: [record.id] }
      assert_response :see_other
    end
  end

  test "unambiguous MyBB, SMF and RubyBoard cases are eligible and original private text is not copied" do
    mybb = archive("mybb18", "reportedcontent", 41, { "rid" => 41, "reportstatus" => 0, "reports" => 1, "reporter_ids" => "11",
      "type" => "post", "uid" => 11, "post_uid" => 10, "id3" => 7, "id2" => 8, "id" => 9, "reason" => "Old concern" })
    smf = archive("smf21", "log_reported", 42, { "id_report" => 42, "closed" => 0, "ignore_all" => 0, "num_reports" => 1,
      "id_member" => 10, "id_board" => 7, "id_topic" => 8, "id_msg" => 9, "body" => "Old body" }, links: refs.except("actor"))
    archive("smf21", "log_reported_comments", 43, { "id_comment" => 43, "id_report" => 42, "id_member" => 11,
      "comment" => "Private comment" }, kind: "report_note")
    ruby = ruby_report(44)
    service = HistoricalReportReview.new("river", @owner)
    assert_equal [:ready, :ready, :ready], service.entries([mybb, smf, ruby]).map(&:status)
    sign_in(@owner)
    assert_no_difference "Report.count" do
      post @preview, params: { records: [mybb.id, smf.id, ruby.id] }
      assert_response :see_other
    end
    token = preview(smf)
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    assert_equal @reporter.id, Report.sole.reporter_id
    assert_nil Report.sole.details
    assert_equal [:duplicate, :duplicate], service.entries([mybb, ruby]).map(&:status)
  end

  test "closed, aggregated, ignored, unverified and changed report targets stay archived" do
    closed = phpbb(id: 12, report_closed: 1)
    invalid = phpbb(id: 13, pm_id: 7)
    aggregate = archive("mybb18", "reportedcontent", 51, { "rid" => 51, "reportstatus" => 0, "reports" => 2,
      "reporter_ids" => "11,12", "type" => "post", "uid" => 11, "post_uid" => 10, "id3" => 7, "id2" => 8, "id" => 9 })
    ignored = archive("smf20", "log_reported", 52, { "id_report" => 52, "closed" => 0, "ignore_all" => 1,
      "num_reports" => 1, "id_member" => 10, "id_board" => 7, "id_topic" => 8, "id_msg" => 9 }, links: refs.except("actor"))
    no_comment = archive("smf20", "log_reported", 53, { "id_report" => 53, "closed" => 0, "ignore_all" => 0,
      "num_reports" => 1, "id_member" => 10, "id_board" => 7, "id_topic" => 8, "id_msg" => 9 }, links: refs.except("actor"))
    contradiction = ruby_report(54)
    archive("rubyboard", "report_resolutions", 55, { "report_id" => 54, "disposition" => "dismissed" }, kind: "decision")
    live = phpbb(id: 56)
    service = HistoricalReportReview.new("river", @owner)
    assert_equal [:closed, :untrusted, :ambiguous, :closed, :ambiguous, :closed, :ready],
      service.entries([closed, invalid, aggregate, ignored, no_comment, contradiction, live]).map(&:status)
    @topic.update!(forum: @other)
    assert_equal :changed_target, service.entries([live]).sole.status
    @topic.update!(forum: @forum)
    @post.update!(revision_number: 1)
    assert_equal :changed_target, service.entries([live]).sole.status
  end

  test "stale preview, tampered selection, expired archive and revoked source mapping never create cases" do
    record = phpbb
    sign_in(@owner)
    token = preview(record)
    @post.update!(body: "Changed title context", revision_number: 1)
    assert_no_difference "Report.count" do
      post @path, params: { approval: token, confirmed: "1" }
      assert_response :see_other
    end
    @post.update!(body: "Current public writing", revision_number: 0)
    token = preview(record.reload)
    travel 21.minutes do
      assert_no_difference "Report.count" do
        post @path, params: { approval: token, confirmed: "1" }
        assert_response :see_other
      end
    end
    token = preview(record.reload)
    ImportReference.find_by!(source: "river", kind: "post").update!(local_id: 999_999)
    assert_no_difference "Report.count" do
      post @path, params: { approval: token, confirmed: "1" }
      assert_response :see_other
      post @preview, params: { records: [record.id, 999_999] }
      assert_response :see_other
    end
    assert_empty HistoricalReportReopening.all
  end

  test "a historical root cannot reopen after a newer reopened case or tombstone and conflicting branches stay private" do
    original = phpbb
    root = BoardMove::ReportReopening.key(original.origin, original.original_table, original.original_id)
    child = ruby_report(88, reopened_from: root, reopened_predecessor: root)
    child_key = BoardMove::ReportReopening.key(child.origin, child.original_table, child.original_id)
    grandchild = ruby_report(89, reopened_from: root, reopened_predecessor: child_key, resolved_at: Time.current.iso8601)
    service = HistoricalReportReview.new("river", @owner)
    assert_equal [:superseded, :superseded, :closed], service.entries([original, child, grandchild]).map(&:status)
    sibling = ruby_report(90, reopened_from: root, reopened_predecessor: child_key)
    assert_equal [:ambiguous, :ambiguous], service.entries([grandchild, sibling]).map(&:status)
    archive("rubyboard", "historical_report_reopenings", 91, { "reopened_from" => root,
      "reopened_predecessor" => BoardMove::ReportReopening.key(sibling.origin, sibling.original_table, sibling.original_id) },
      kind: BoardMove::ReportReopening::TOMBSTONE, links: {})
    assert_equal :superseded, service.entries([sibling]).sole.status
  end

  test "private export preserves original evidence and validated provenance for a reopened report" do
    original = phpbb
    sign_in(@owner)
    token = preview(original)
    post @path, params: { approval: token, confirmed: "1" }
    receipt = HistoricalReportReopening.sole
    Dir.mktmpdir do |dir|
      key = Pathname.new(dir).join("key")
      BoardMove::HistoryCipher.generate(key)
      previous = ENV["HISTORY_KEY_FILE"]
      begin
        ENV["HISTORY_KEY_FILE"] = key.to_s
        package_path = Pathname.new(dir).join("out").tap { |path| path.mkdir(0o700) }
        BoardMove::Export.run(package_path)
        reports = []
        BoardMove::Package.new(package_path).each do |section|
          reports << section["record"] if section["type"] == "history" && section.dig("record", "kind") == "report"
        end
        assert reports.any? { |row| row["origin"] == original.origin }
        reopened = reports.find { |row| row.dig("data", "reopened_from") == receipt.report_key }
        assert reopened
        assert_equal receipt.record_key, reopened.dig("data", "reopened_predecessor")
        assert_nil reopened.dig("data", "details")
        Report.sole.destroy!
        assert_nil receipt.reload.report_id
        assert_equal :already_reopened, HistoricalReportReview.new("river", @owner).entries([original]).sole.status
        discarded_path = Pathname.new(dir).join("discarded").tap { |path| path.mkdir(0o700) }
        BoardMove::Export.run(discarded_path)
        markers = []
        BoardMove::Package.new(discarded_path).each do |section|
          markers << section["record"] if section["type"] == "history" && section.dig("record", "kind") == BoardMove::ReportReopening::TOMBSTONE
        end
        assert_equal({ "reopened_from" => receipt.report_key, "reopened_predecessor" => receipt.record_key }, markers.sole["data"])
      ensure
        ENV["HISTORY_KEY_FILE"] = previous
      end
    end
  end

  test "Spanish owners receive localized review prompts and the live case label" do
    record = phpbb
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get @path
    assert_response :success
    assert_select "h1", "Revisar denuncias históricas para reabrirlas"
    assert_select "article", /Disponible para vista previa/
    token = preview(record)
    assert_select "input[type=submit][value='Reabrir denuncias seleccionadas']"
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    get moderation_report_path(Report.sole)
    assert_includes response.body, "Denuncia histórica reabierta"
    assert_select ".translation_missing", count: 0
  end

  private

  def imported_member(name, original)
    member = Member.create!(name: name, suspended_at: Time.current)
    ArchiveIdentity.create!(member: member, status: "active", earlier_name: name)
    ImportReference.create!(source: "river", kind: "author", original_id: original, local_id: member.id, original_name: name)
    member
  end

  def link(kind, id, object)
    ImportReference.create!(source: "river", kind: kind, original_id: id, local_id: object.id)
  end

  def grant(member, forum)
    group = Group.create!(name: "Review #{member.name}")
    group.members << member
    forum.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true, can_moderate: true)
  end

  def refs = { "actor" => 11, "member" => 10, "forum" => 7, "topic" => 8, "post" => 9 }

  def archive(engine, table, id, data, kind: "report", links: refs)
    row = BoardMove::HistoryRecord.build({ "kind" => kind, "table" => table, "id" => id, "time" => 1_608_000_000,
      "data" => data }.merge(links), engine: engine, origin: @origin)
    BoardMove::HistoryImport.new("river").add(row, issues: [])
  end

  def phpbb(id: 1, **overrides)
    archive("phpbb33", "reports", id, { "report_id" => id, "report_closed" => 0, "pm_id" => 0,
      "user_id" => 11, "current_poster_id" => 10, "current_forum_id" => 7, "current_topic_id" => 8,
      "post_id" => 9, "report_text" => "Stale confidential accusation" }.merge(overrides.stringify_keys))
  end

  def ruby_report(id, **overrides)
    archive("rubyboard", "reports", id, { "reporter_id" => 11, "author_id" => 10, "forum_id" => 7, "post_id" => 9,
      "resolved_at" => nil }.merge(overrides.stringify_keys))
  end

  def preview(record)
    post @preview, params: { records: [record.id] }
    assert_response :success
    assert_select "input[name=approval]" do |elements|
      return elements.first["value"]
    end
  end
end
