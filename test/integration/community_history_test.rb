require "test_helper"

class CommunityHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("community-records-")).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("history")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @owner = create_member(name: "Host", role: "owner")
    @record = BoardMove::HistoryRecord.build({
      "kind" => "announcement", "table" => "announcements", "id" => 40, "time" => 1_608_000_000, "actor" => 13, "forum" => 14,
      "data" => { "aid" => 40, "fid" => 14, "uid" => 13, "subject" => "Earlier notice", "message" => "Private <em>July</em>",
        "startdate" => 1_608_000_000, "enddate" => 1_608_009_000, "allowhtml" => 1, "allowmycode" => 1, "allowsmilies" => 1 }
    }, engine: "mybb18", origin: SecureRandom.hex(16))
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a private announcement survives a staged import and export without publication" do
    package = source
    refute_includes package.directory.join("records.jsonl").read, "Earlier notice"
    report = BoardMove::Inventory.report(package.directory)
    assert_equal({ "announcement" => 1 }, report[:history_by_kind])
    assert_equal({ "mybb18.announcements" => 1 }, report[:community_history])
    assert_equal 1, report.dig(:table_review, :partial_mapping, "announcements")
    trial = BoardMove::Import.new(package.directory, source: "lake")
    assert_no_difference "ImportedHistory.count" do
      trial.run
    end
    BoardMove::StagedImport.new(package.directory, source: "lake").resume!(apply: trial.approval, batch_size: 1)
    assert_equal 1, MoveReceipt.sole.review.dig(:partial_mapping, "announcements")
    saved = ImportedHistory.sole
    assert_equal @record.fetch("data"), saved.fields
    refute_includes saved.payload_before_type_cast, "Earlier notice"
    assert_equal Forum.sole.id, saved.forum_id
    assert_equal ArchiveIdentity.sole.member_id, saved.actor_id
    assert_equal 1, Topic.count
    assert_empty Alert.all
    assert_empty ForumGrant.all
    assert_nil BoardSetting.find_by(id: 1)&.announcement.presence
    get admin_imported_histories_path("lake", kind: "announcement")
    assert_redirected_to new_session_path
    sign_in(@owner)
    get admin_import_audit_path("lake")
    assert_response :ok
    link = fields_admin_transfer_path(profile: "mybb18", handling: "all", q: "announcements.")
    assert_select ".move-receipt a[href=?]", link
    get link
    assert_select ".field-guide-key code", text: "announcements.message"
    assert css_select(".field-guide-key code").all? { |field| field.text.start_with?("announcements.") }
    get admin_imported_histories_path("lake", kind: "announcement")
    assert_response :ok
    assert_includes response.body, "Announcement"
    refute_includes response.body, "Earlier notice"
    refute_includes response.body, "July"

    destination = @root.join("out").tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(destination)
    assert BoardMove::HistoryComparison.compare(package.directory, destination)[:ok]
    # The earlier MyBB record is still present. No native MyBB source
    # table was read when RubyBoard exported it.
    copy = BoardMove::Inventory.report(destination)
    assert_equal report[:community_history], copy[:community_history]
    refute copy.dig(:table_review, :partial_mapping).key?("announcements")
    file = @root.join("private.jsonl")
    assert_equal({ "announcement" => 1 }, BoardMove::HistoryReview.write(destination, file))
    assert_equal 0o600, file.stat.mode & 0o777
    returned = JSON.parse(file.read)
    assert_equal @record.fetch("data"), returned.fetch("data")
    assert_equal @record.fetch("original"), returned.fetch("original")
    assert_equal saved.forum_id, returned.fetch("forum")
  end

  test "an archive of old community records does not imply a live table was captured" do
    review = BoardMove::Inventory.review("mybb18", { "announcements" => 8 }, { "history" => 15 })
    assert_equal 8, review.dig(:no_mapping, "announcements")
    review = BoardMove::Inventory.review("phpbb33", { "announcements" => 8 }, { "history" => 15 },
      captured: { "community" => ["announcements"] })
    assert_equal 8, review.dig(:no_mapping, "announcements")
  end

  test "staff actions, earlier alerts and visits only mark supported, freshly captured tables" do
    { "phpbb33" => %w[notifications], "mybb18" => %w[adminlog promotionlogs delayedmoderation massemails],
      "smf21" => %w[log_boards log_spider_stats log_subscribed user_alerts] }.each do |profile, names|
      tables = names.index_with(12)
      counts = { "history" => 42 }
      assert_equal tables, BoardMove::Inventory.review(profile, tables, counts)[:no_mapping]
      captured = { "history" => names + ["local_notes"] }
      result = BoardMove::Inventory.review(profile, tables.merge("local_notes" => 1), counts, captured: captured)
      assert_equal tables, result[:partial_mapping]
      assert_equal({ "local_notes" => 1 }, result[:no_mapping])
      assert_empty BoardMove::Inventory.review(profile, tables, {}, captured: captured)[:partial_mapping]
    end
  end

  test "community history binds the engine, native identity and allowlisted fields" do
    data = @record.fetch("data")
    [{ "engine" => "smf21" }, { "table" => "users" }, { "kind" => "word_rule" },
      { "time" => 3 }, { "id" => 7 }, { "original" => { "actor" => 1, "forum" => 14 } },
      { "data" => data.except("message") }, { "data" => data.merge("password" => "unexpected") },
      { "expires" => 1_900_000_000 }].each do |change|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(@record.merge(change)) }
    end
  end

  private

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
      out.add_history(@record, preserved: true)
      out.add("table", table: "announcements", rows: 1, community_captured: true)
    end
    package
  end
end
