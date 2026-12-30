require "test_helper"

class StaffHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("staff-history-")).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    @old_flag = ENV["PRESERVE_STAFF_HISTORY"]
    key = @root.join("history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    ENV.delete("PRESERVE_STAFF_HISTORY")
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Reader")
    @origin = SecureRandom.hex(16)
    @records = [record("adminlog", "admin_action", 1, { "uid" => 13, "dateline" => 1_608_000_000,
        "module" => "forum-management", "action" => "edit", "data" => 'a:1:{i:0;s:12:"Private mark";}' }),
      record("adminlog", "admin_action", 2, { "uid" => 13, "dateline" => 1_608_000_000,
        "module" => "forum-management", "action" => "edit", "data" => 'a:1:{i:0;s:12:"Private mark";}' }),
      record("adminlog", "admin_action", 3, { "uid" => 13, "dateline" => 1_608_000_001,
        "module" => "config-banning", "action" => "add", "data" => nil, "data_omission" => "unreviewed_admin_module" }),
      record("promotionlogs", "promotion_event", 23, { "plid" => 23, "pid" => 4, "uid" => 13,
        "oldusergroup" => "2,3", "newusergroup" => 9, "dateline" => 1_608_000_003, "type" => "primary" }),
      record("delayedmoderation", "scheduled_moderation", 29, { "did" => 29, "type" => "openclosethread",
        "delaydateline" => 2_000_000_000, "uid" => 13, "fid" => 14, "tids" => "1,4,8",
        "dateline" => 1_608_000_004, "inputs" => 'a:1:{i:0;s:12:"Private mark";}' }),
      record("massemails", "mass_mail_content", 81, { "mid" => 81, "uid" => 13, "dateline" => 1_608_000_005,
        "subject" => "Archived broadcast", "message" => "Private mark, 192.0.2.3", "htmlmessage" => "<b>Private mark</b>",
        "type" => 0, "format" => 2 })]
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    ENV["PRESERVE_STAFF_HISTORY"] = @old_flag
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "private staff history survives staged import and private return without any active effects or web disclosure" do
    package = source
    refute_includes package.directory.join("records.jsonl").read, "Private mark"
    trial = BoardMove::Import.new(package.directory, source: "lake")
    assert_no_difference "ImportedHistory.count" do
      trial.run
    end
    BoardMove::StagedImport.new(package.directory, source: "lake").resume!(apply: trial.approval, batch_size: 1)
    saved = ImportedHistory.order(:id).to_a
    assert_equal @records, saved.map(&:transfer)
    assert saved.all? { |row| row.actor_id.nil? && row.member_id.nil? && row.forum_id.nil? && row.topic_id.nil? && row.post_id.nil? }
    refute_includes saved.map(&:payload_before_type_cast).join, "Private mark"
    assert_equal 1, Topic.count
    assert_not Topic.sole.locked?
    assert_empty Alert.all
    assert_empty ForumGrant.all
    assert_empty ModerationEvent.all
    assert_empty PrivateMessage.all
    assert_empty ImportedMessage.all
    assert_empty Membership.all
    assert_empty ActionMailer::Base.deliveries
    assert_empty ImportedHistory.reviewable

    get admin_import_audit_path("lake")
    assert_redirected_to new_session_path
    sign_in(@reader)
    get admin_import_audit_path("lake")
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    statements = []
    observer = ->(*args) { statements << args.last[:sql] if args.last[:sql].match?(/\ASELECT .* FROM "imported_histories"/) }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { get admin_import_audit_path("lake") }
    assert_response :success
    assert_select ".staff-history-audit", /3 control panel actions.*1 promotion event.*1 scheduled moderation entry.*1 broadcast draft or message/m
    assert_select ".staff-history-audit code", "bin/forum-move review-history"
    refute_includes response.body, "Private mark"
    refute_includes response.body, "Archived broadcast"
    refute_includes statements.join, '"imported_histories"."payload"'
    BoardMove::StaffHistory::KINDS.each do |kind|
      get admin_imported_histories_path("lake", kind: kind)
      assert_response :not_found
    end
    get admin_imported_histories_path("lake")
    assert_response :success
    assert_select "article", count: 0

    destination = @root.join("out").tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(destination)
    assert BoardMove::HistoryComparison.compare(package.directory, destination)[:ok]
    reviewed = @root.join("private.jsonl")
    counts = BoardMove::HistoryReview.write(destination, reviewed)
    assert_equal({ "admin_action" => 3, "promotion_event" => 1, "scheduled_moderation" => 1, "mass_mail_content" => 1 }, counts)
    assert_equal 0o600, reviewed.stat.mode & 0o777
    assert_equal @records, reviewed.read.lines.map { |line| JSON.parse(line) }.select { |row| BoardMove::StaffHistory::KINDS.include?(row["kind"]) }
  end

  test "staff record validation binds the native identity, kinds, shape and opaque field omissions" do
    sample = @records.first
    data = sample.fetch("data")
    [ { "engine" => "phpbb33" }, { "kind" => "promotion_event" }, { "table" => "users" }, { "time" => 42 },
      { "actor" => 13, "original" => { "actor" => 13 } }, { "expires" => 2_000_000_000 },
      { "data" => data.merge("ipaddress" => "192.0.2.1") }, { "data" => data.except("data") },
      { "data" => data.merge("module" => "config-banning") }, { "data" => data.merge("data" => "192.0.2.1") },
      { "data" => data.merge("data" => "2001:db8::1") }, { "data" => data.merge("data" => "password") },
      { "data" => data.merge("data" => nil) }, { "data" => data.merge("data_omission" => "invalid_text") } ].each do |change|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(sample.merge(change)) }
    end
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(@records.last.merge("id" => 82)) }
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(@records.last.merge("data" => @records.last["data"].merge("conditions" => "unexpected"))) }
    @records.each { |row| assert_equal row, BoardMove::HistoryRecord.validate!(row) }
  end

  private

  def record(table, kind, id, fields)
    BoardMove::HistoryRecord.build({ "table" => table, "kind" => kind, "id" => id, "time" => fields.fetch("dateline"),
      "data" => fields }, engine: "mybb18", origin: @origin)
  end

  def source
    package = BoardMove::Package.new(@root.join("in").tap { |dir| dir.mkdir(0o700) })
    package.write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "mybb18")
        writer.add("forum", id: 14, name: "Gallery")
        writer.add("topic", id: 1, title: "Lakeside walk", pinned: false, locked: false)
        writer.add("post", id: 1, author: 13, name: "Marta", time: 1_600_000_100, body: "A photo")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 14, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 13, name: "Marta", time: 1_600_000_000, signature: "", status: "active")
      @records.each { |entry| out.add_history(entry, preserved: true) }
    end
    package
  end
end
