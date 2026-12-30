require "test_helper"

class PersonalReportExportsTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @owner = create_member(name: "CaseOwner", role: "owner")
    @reviewer = create_member(name: "SecondOwner", role: "owner")
    @reader = create_member(name: "ReportingMember")
    @writer = create_member(name: "WarnedMember")
    @other = create_member(name: "AnotherReader")
    @forum = Forum.create!(category: Category.create!(name: "Club"), name: "Workshop", access_mode: "public")
  end

  test "each side receives only its own report, warning and appeal data, even when the owner reviewed the case" do
    post = @forum.start_topic(@writer, "Discussion", "Earlier evidence snapshot").posts.first
    report = Report.submit!(@reader, post.id, category: "harassment", details: "Reporter's original explanation", revision: post.revision_number)
    report.claim!(@owner)
    report.add_note!(@owner, "Confidential staff observation")
    report.resolve!(@owner, disposition: "warning", reason: "Warning addressed to writer")
    other_report = submit_report(@other, post, "Unrelated report explanation")
    other_report.claim!(@reviewer)
    other_report.resolve!(@reviewer, disposition: "dismissed", reason: "Private dismissal reason")
    post.update!(body: "Current public writing")

    sign_in(@reader)
    get personal_export_path
    assert_response :ok
    assert_includes response.body, "Your reports, warnings and appeals in forums you can read"
    post personal_export_path, params: { current_password: "incorrect password" }
    assert_response :unprocessable_content
    zip = download
    assert_equal "off", JSON.parse(zip.fetch("profile.json")).fetch("alert_mail_frequency")
    reporter_row = records(zip, "report_receipt").sole
    assert_equal({ "type" => "report_receipt", "id" => report.id, "category" => "harassment",
      "details" => "Reporter's original explanation", "created_at" => report.created_at.utc.iso8601(6),
      "status" => "closed", "forum_id" => @forum.id, "forum" => @forum.name, "post_id" => post.id }, reporter_row)
    assert_empty records(zip, "warning")
    refute_match(/Warning addressed to writer|Confidential staff observation|Earlier evidence snapshot|Unrelated report explanation|Private dismissal reason/, zip.fetch("data.jsonl"))
    delete session_path

    report.appeal_warning!(@writer, "My own appeal statement")
    sign_in(@writer)
    pending_zip = download
    pending = records(pending_zip, "warning").sole
    assert_equal [report.id, @forum.id, @forum.name, post.id, "Warning addressed to writer"], pending.values_at("id", "forum_id", "forum", "post_id", "reason")
    assert_equal report.reload.warning_read_at.utc.iso8601(6), pending.fetch("warning_read_at")
    assert_equal({ "statement" => "My own appeal statement", "created_at" => report.appeal.created_at.utc.iso8601(6),
      "status" => "pending" }, pending.fetch("appeal"))
    assert_empty records(pending_zip, "report_receipt")
    assert_warning_privacy(pending_zip)

    report.claim!(@reviewer)
    report.review!(@reviewer, outcome: "overturned", reason: "Appeal decision shown to writer")
    reviewed_zip = download
    reviewed = records(reviewed_zip, "warning").sole
    assert_equal [nil, report.reload.updated_at.utc.iso8601(6)], reviewed.values_at("warning_read_at", "updated_at")
    assert_equal({ "statement" => "My own appeal statement", "created_at" => report.appeal.created_at.utc.iso8601(6),
      "status" => "overturned", "review_reason" => "Appeal decision shown to writer" }, reviewed.fetch("appeal"))
    assert_warning_privacy(reviewed_zip)
    delete session_path

    sign_in(@reader)
    zip = download
    assert_equal reporter_row, records(zip, "report_receipt").sole
    assert_empty records(zip, "warning")
    refute_match(/My own appeal statement|Appeal decision shown to writer|Warning addressed to writer/, zip.fetch("data.jsonl"))
    delete session_path

    sign_in(@owner)
    zip = download
    assert_empty records(zip, "report_receipt")
    assert_empty records(zip, "warning")
    refute_match(/Reporter's original explanation|Confidential staff observation|Earlier evidence snapshot|Warning addressed to writer|My own appeal statement|Appeal decision shown to writer/, zip.fetch("data.jsonl"))
  end

  test "moved or removed posts lose their live receipt link and revoked original forums lose their receipts" do
    moved = @forum.start_topic(@writer, "Eventually moved", "Moved post text")
    removed = @forum.start_topic(@writer, "Eventually hidden", "Removed post text")
    live = @forum.start_topic(@writer, "Stays here", "Live post text")
    moved_post, removed_post, live_post = [moved, removed, live].map { |topic| topic.posts.first }
    moved_report = warn(moved_post, "My moved report", "Warning in original forum")
    removed_report = warn(removed_post, "My removed report", "Warning for removed post")
    live_report = warn(live_post, "My live report", "Warning for live post")
    destination = @forum.category.forums.create!(name: "Other workshop", access_mode: "public")
    moved.update!(forum: destination)
    removed_post.update_column(:removed_at, Time.current)

    sign_in(@reader)
    receipts = records(download, "report_receipt").index_by { |row| row.fetch("id") }
    assert_equal [moved_report.id, removed_report.id, live_report.id].sort, receipts.keys.sort
    [moved_report, removed_report].each do |report|
      row = receipts.fetch(report.id)
      assert_equal @forum.id, row.fetch("forum_id")
      assert_not row.key?("post_id")
    end
    assert_equal live_post.id, receipts.fetch(live_report.id).fetch("post_id")
    destination.update!(access_mode: "staff", name: "Hidden destination")
    zip = download
    assert_equal receipts, records(zip, "report_receipt").index_by { |row| row["id"] }
    refute_match(/Hidden destination|Eventually moved|Moved post text|Eventually hidden|Removed post text/, zip.fetch("data.jsonl"))
    delete session_path

    sign_in(@writer)
    warnings = records(download, "warning").index_by { |row| row.fetch("id") }
    assert_not warnings.fetch(moved_report.id).key?("post_id")
    assert_not warnings.fetch(removed_report.id).key?("post_id")
    assert_equal live_post.id, warnings.fetch(live_report.id).fetch("post_id")
    @forum.update!(access_mode: "staff", name: "Revoked original forum")
    zip = download
    assert_empty records(zip, "warning")
    refute_match(/Revoked original forum|Hidden destination|Warning in original forum|Warning for removed post|Warning for live post/, zip.fetch("data.jsonl"))
    delete session_path

    sign_in(@reader)
    zip = download
    assert_empty records(zip, "report_receipt")
    refute_match(/Revoked original forum|My moved report|My removed report|My live report/, zip.fetch("data.jsonl"))
  end

  test "message-report receipts exclude evidence, other delivery copies and expired reports" do
    ordinary = PrivateMessage.create!(sender: @writer, recipient: @reader, body: "Ordinary evidence text",
      submission_key: SecureRandom.hex(16), created_at: 179.days.ago)
    handled = MessageReport.submit!(@reader, ordinary.id.to_s, "harassment")
    MessageReport.resolve!(@owner, handled.id, "handled")
    imported = ImportedMessage.create!(sender: @writer, sent_copy: false, body: "Imported evidence text",
      expires_at: 2.hours.from_now)
    received = imported.recipients.create!(member: @reader, kept: true, blind: true, opened: false)
    hidden = imported.recipients.create!(member: @other, kept: true, blind: true, opened: false)
    pending = MessageReport.submit!(@reader, "", "unsafe", imported_recipient_id: received.id.to_s)
    another = MessageReport.submit!(@other, "", "spam", imported_recipient_id: hidden.id.to_s)

    aged_message = PrivateMessage.create!(sender: @writer, recipient: @reader, body: "Old reported text", submission_key: SecureRandom.hex(16),
      created_at: 150.days.ago)
    aged = MessageReport.submit!(@reader, aged_message.id.to_s, "spam")
    aged.update_column(:created_at, 89.days.ago)

    # The reports' own retention is independent of the underlying message.
    travel 2.days do
      sign_in(@reader)
      zip = download
      rows = records(zip, "message_report_receipt").index_by { |row| row.fetch("id") }
      assert_equal [handled.id, pending.id].sort, rows.keys.sort
      assert_equal({ "type" => "message_report_receipt", "id" => handled.id, "category" => "harassment",
        "created_at" => handled.created_at.utc.iso8601(6), "author" => @writer.name, "expires_at" => handled.expires_at.iso8601(6),
        "status" => "closed", "outcome" => "handled" }, rows.fetch(handled.id))
      assert_equal({ "type" => "message_report_receipt", "id" => pending.id, "category" => "unsafe",
        "created_at" => pending.created_at.utc.iso8601(6), "author" => @writer.name, "expires_at" => pending.expires_at.iso8601(6),
        "status" => "awaiting_review" }, rows.fetch(pending.id))
      refute_match(/Ordinary evidence text|Imported evidence text|AnotherReader|CaseOwner|private_message_id|imported_recipient_id|reporter_id|reviewer_id/, zip.fetch("data.jsonl"))
      assert_not_includes rows.keys, aged.id
      assert_not_includes rows.keys, another.id
      delete session_path

      sign_in(@other)
      assert_equal [another.id], records(download, "message_report_receipt").pluck("id")
      delete session_path
      [@writer, @owner].each do |member|
        sign_in(member)
        assert_empty records(download, "message_report_receipt")
        delete session_path
      end
    end
  end

  test "email alert consent is exported only for the current verified address and exports nothing about delivery infrastructure" do
    assert AlertMail.configure(@reader, "daily")
    assert AlertMail.configure(@other, "hourly")
    settings = AlertMail.find_by!(member: @reader)
    settings.update!(lease: "secret-lease", batch_end: 7, failures: 2)
    persisted = settings.attributes
    sign_in(@reader)
    zip = download
    assert_equal "daily", JSON.parse(zip.fetch("profile.json")).fetch("alert_mail_frequency")
    assert_equal persisted, settings.reload.attributes
    refute_match(/#{Regexp.escape(settings.nonce)}|#{Regexp.escape(settings.address_digest)}|secret-lease|through_id|batch_end|bounced_at|due_at|failures/, zip.fetch("profile.json"))
    assert_empty ActionMailer::Base.deliveries
    delete session_path

    @reader.update!(email: "updated@example.test", verified_at: Time.current)
    sign_in(@reader)
    assert_equal "off", JSON.parse(download.fetch("profile.json")).fetch("alert_mail_frequency")
    assert_equal persisted, settings.reload.attributes
    assert AlertMail.configure(@reader, "hourly")
    assert_equal "hourly", JSON.parse(download.fetch("profile.json")).fetch("alert_mail_frequency")
    AlertMail.suppress!(@reader.email)
    assert_equal "off", JSON.parse(download.fetch("profile.json")).fetch("alert_mail_frequency")
    delete session_path

    @reader.update!(email: nil, verified_at: nil, email_less_status: "active", locale: "es-ES")
    post session_path, params: { email: @reader.name, password: PASSWORD }
    assert_response :redirect
    get personal_export_path
    assert_includes response.body, "Tus informes, advertencias y apelaciones en los foros que puedes leer"
    assert_equal "off", JSON.parse(download.fetch("profile.json")).fetch("alert_mail_frequency")
    assert_equal "hourly", AlertMail.find_by!(member: @other).frequency
    assert_empty ActionMailer::Base.deliveries
  end

  test "message report expiry uses one cutoff even if a large ZIP crosses it" do
    travel_to Time.current.change(usec: 0)
    @forum.start_topic(@reader, "Own writing", "A readable post")
    message = PrivateMessage.create!(sender: @writer, recipient: @reader, body: "Reported message",
      submission_key: SecureRandom.hex(16), created_at: 100.days.ago)
    report = MessageReport.submit!(@reader, message.id.to_s, "spam")
    report.update_column(:created_at, Time.current.utc - MessageReport::RETENTION + 1.second)
    advanced = false
    observer = lambda do |*args|
      next if advanced || args.last[:class_name] != "Post"

      advanced = true
      travel_to(report.expires_at + 1.second)
    end
    ActiveSupport::Notifications.subscribed(observer, "instantiation.active_record") do
      archive = PersonalArchive.new(@reader).build
      assert_equal [report.id], records(unpack(archive.read), "message_report_receipt").pluck("id")
    ensure
      archive&.close
    end
    assert advanced
    assert report.expires_at.past?
    file = PersonalArchive.new(@reader).build
    assert_empty records(unpack(file.read), "message_report_receipt")
  ensure
    file&.close
    travel_back
  end

  test "verified offline export follows current read access and closed accounts cannot generate a copy" do
    open_post = @forum.start_topic(@writer, "Open", "Open post").posts.first
    open_report = submit_report(@reader, open_post, "Own public report")
    restricted_forum = @forum.category.forums.create!(name: "Members only", access_mode: "members")
    restricted_post = restricted_forum.start_topic(@writer, "Members only topic", "Members only text").posts.first
    restricted_report = submit_report(@reader, restricted_post, "Own restricted report")
    login = @reader.sessions.create!(token_digest: "stale-report-export", user_agent: "Firefox", last_seen_at: Time.current)
    @reader.update!(suspended_at: Time.current)
    assert_raises(PersonalArchive::SignedOut) { PersonalArchive.new(@reader).build(login: login) }
    file = PersonalArchive.new(@reader).build
    assert_equal [open_report.id], records(unpack(file.read), "report_receipt").pluck("id")
    file.close

    AccountClosure.reapply!(@reader, confirmation: @reader.name)
    assert Report.exists?(restricted_report.id)
    assert_raises(PersonalArchive::SignedOut) { PersonalArchive.new(@reader).build }
  ensure
    file&.close unless file&.closed?
  end

  private

  def submit_report(member, post, detail)
    Report.submit!(member, post.id, category: "spam", details: detail, revision: post.revision_number)
  end

  def warn(post, details, reason)
    report = submit_report(@reader, post, details)
    report.claim!(@owner)
    report.resolve!(@owner, disposition: "warning", reason: reason)
    report
  end

  def assert_warning_privacy(zip)
    refute_match(/ReportingMember|CaseOwner|SecondOwner|Reporter's original explanation|Confidential staff observation|Earlier evidence snapshot|Unrelated report explanation|Private dismissal reason|reporter_id|assignee_id|resolver_id|reviewer_id|staff_note/, zip.fetch("data.jsonl"))
  end

  def records(zip, kind)
    zip.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == kind }
  end

  def download
    post personal_export_path, params: { current_password: PASSWORD, member_id: @other.id }
    assert_response :ok
    assert_includes response.headers["Cache-Control"], "no-store"
    unpack(response.body.b)
  end

  def unpack(bytes)
    Zip::File.open_buffer(StringIO.new(bytes.b)) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read] }
    end
  end
end
