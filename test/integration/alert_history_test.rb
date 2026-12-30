require "test_helper"

class AlertHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("earlier-alerts")).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @owner = create_member(name: "Host", role: "owner")
    @origin = SecureRandom.hex(16)
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "claimed recipients see only their own past state without restoring suppressed content or firing alerts" do
    records = (1..26).map { |id| smf(id) } + [smf(27, member: 91, action: "quote")]
    input = import(records)
    saved = ImportedHistory.find_by!(original_id: 26)
    refute_includes saved.payload_before_type_cast, "DO-NOT-SHOW"
    refute_includes input.join("records.jsonl").read, "DO-NOT-SHOW"
    assert_empty ImportedHistory.reviewable
    get earlier_alerts_path
    assert_redirected_to new_session_path
    sign_in(@owner)
    get alerts_path
    assert_select "a[href=?]", earlier_alerts_path, count: 0
    get earlier_alerts_path(member_id: saved.member_id)
    assert_response :not_found
    get admin_imported_histories_path("lake", kind: "alert_history")
    assert_response :not_found
    delete session_path
    identity = ArchiveIdentity.find_by!(member_id: saved.member_id)
    assert_empty EarlierAlert.for_member(identity.member)
    # A sign-in alone must never expose an unclaimed imported identity.
    signed_in = Member.find(identity.member_id)
    signed_in.assign_attributes(password: "correct horse battery staple", suspended_at: nil, email_less_status: "active")
    assert signed_in.login_allowed?
    assert_empty EarlierAlert.for_member(signed_in)
    member = claim(identity)
    self.post session_path, params: { email: member.name, password: "correct horse battery staple" }
    get alerts_path
    assert_select "a[href=?]", earlier_alerts_path, text: "Earlier alerts"
    get earlier_alerts_path
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".board-alert", count: 25
    assert_select ".board-alert strong", text: "Mention", count: 25
    assert_select ".board-alert a, .board-alert img, .alert-new", count: 0
    assert_includes response.body, "Unread at the time"
    refute_match(/DO-NOT-SHOW|Old private title|previous\.invalid|Quote/, response.body)
    member.update!(locale: "es-ES")
    get earlier_alerts_path(page: 2)
    assert_response :success
    assert_select "h1", text: "Avisos anteriores"
    assert_select ".board-alert strong", text: "Mención", count: 1
    assert_includes response.body, "Leído"
    self.post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      data = zip.read("data.jsonl")
      refute_match(/DO-NOT-SHOW|Old private title|previous\.invalid|notification_type_id/, data)
      alerts = data.lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "earlier_alert" }
      assert_equal 26, alerts.size
      assert_equal %w[category engine occurred_at read type], alerts.first.keys.sort
      assert_equal ["mention", "smf21", true, Time.at(1_630_000_001).utc.iso8601(6)],
        alerts.first.values_at("category", "engine", "read", "occurred_at")
      assert_equal false, alerts.last["read"]
    end
    patch read_all_alerts_path
    assert_equal 0, saved.reload.fields.fetch("is_read")
    assert_empty Alert.all
    assert_empty AlertMail.all

    destination = @root.join("returned").tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(destination)
    assert BoardMove::HistoryComparison.compare(input, destination)[:ok]
    file = @root.join("offline-review")
    assert_equal({ "alert_history" => 27 }, BoardMove::HistoryReview.write(destination, file))
    returned = file.readlines.map { |line| JSON.parse(line) }.find { |r| r["id"] == 26 }
    assert_equal records[25]["data"], returned["data"]
    assert_equal member.id, returned["member"]
    assert_equal({ "member" => 90 }, returned["original"])
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_equal 27, ImportedHistory.sole.original_id
  end

  test "only exact built-in phpBB type names have friendly labels" do
    records = [phpbb(1), phpbb(2, name: nil), phpbb(3, name: "DO-NOT-SHOW<tag>")]
    import(records)
    member = claim(ArchiveIdentity.find_by!(member_id: ImportedHistory.first.member_id))
    self.post session_path, params: { email: member.name, password: "correct horse battery staple" }
    get earlier_alerts_path
    assert_response :success
    assert_select ".board-alert strong", text: "Reply", count: 1
    assert_select ".board-alert strong", text: "Alert", count: 2
    refute_match(/DO-NOT-SHOW|Old private title|notification\.type|item_parent_id/, response.body)
  end

  test "typed historical notification data binds recipient, identity, dates and exact source fields" do
    [phpbb(1), smf(1)].each do |row|
      [{ "id" => 9 }, { "engine" => "phpbb30" }, { "time" => 0 },
        { "original" => { "member" => 22 } }, { "expires" => 1_900_000_000 },
        { "data" => row["data"].merge("notification_data" => "") }].each do |change|
        assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row.merge(change)) }
      end
    end
    [[phpbb(1), "notification_read", 2], [phpbb(1), "notification_type_name", "a" * 256],
      [smf(1), "is_read", -1], [smf(1), "extra", "a" * 65_536]].each do |row, key, value|
      row["data"][key] = value
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row) }
    end
  end

  private

  def smf(id, member: 90, action: "mention")
    fields = { "id_alert" => id, "id_member" => member, "alert_time" => 1_630_000_000 + id,
      "id_member_started" => 91, "content_type" => "msg", "member_name" => "DO-NOT-SHOW",
      "content_action" => action, "content_id" => 5, "is_read" => id.odd? ? 1_680_000_000 : 0,
      "extra" => '{"content_link":"https://previous.invalid/","content_subject":"DO-NOT-SHOW"}' }
    history("smf21", "user_alerts", member, id, fields.fetch("alert_time"), fields)
  end

  def phpbb(id, name: "notification.type.post")
    fields = { "notification_id" => id, "notification_type_id" => 22,
      "notification_type_name" => name, "user_id" => 90, "item_id" => 5, "item_parent_id" => 4,
      "notification_read" => 0, "notification_time" => 1_600_000_000 }.compact
    history("phpbb32", "notifications", 90, id, fields.fetch("notification_time"), fields)
  end

  def history(engine, table, member, id, time, data)
    BoardMove::HistoryRecord.build({ "kind" => "alert_history", "table" => table,
      "id" => id, "time" => time, "member" => member, "data" => data }, engine: engine, origin: @origin)
  end

  def claim(identity)
    code = identity.issue!(@owner, "correct horse battery staple")
    ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
  end

  def import(records)
    dir = @root.join("input").tap { |path| path.mkdir(0o700) }
    engine = records.first.fetch("engine")
    BoardMove::Package.new(dir).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 3, name: "Old staff forum")
        writer.add("topic", id: 4, title: "Old private title", pinned: false, locked: false)
        writer.add("post", id: 5, author: 91, name: "Chris", time: 1_500_000_100, body: "Original post")
        writer.finish
      end
      out.add("section", id: 1, name: "Earlier", position: 1)
      out.add("branch", id: 3, section: 1, parent: 0, position: 1, description: "", access: "staff")
      { 90 => "Robin", 91 => "Chris" }.each do |id, name|
        out.add("member", id: id, name: name, time: 1_500_000_000, signature: "", status: "active")
      end
      records.each { |record| out.add_history(record, preserved: true) }
    end
    trial = BoardMove::Import.new(dir, source: "lake")
    assert_no_difference "ImportedHistory.count" do
      trial.run
    end
    BoardMove::StagedImport.new(dir, source: "lake").resume!(apply: trial.approval, batch_size: 4)
    dir
  end
end
