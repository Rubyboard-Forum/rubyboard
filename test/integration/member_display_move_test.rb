require "test_helper"

class MemberDisplayMoveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @legacy = { "engine" => "mybb18", "offset" => 345, "dst" => 2, "dst_active" => 0,
      "language" => "spanish", "locale" => "es-ES", "date_format" => "d-m-Y", "time_format" => "H:i" }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a claimed reader gets their clock in the profile and can replace it without resetting other transferred fields" do
    owner = create_member(name: "Host", role: "owner")
    other = create_member(name: "Marta")
    original = write_display(@legacy)
    trial = BoardMove::Import.new(original, source: "club")
    assert_no_difference %w[ArchiveIdentity.count MoveReceipt.count Member.count] do
      trial.run
    end
    assert trial.issues.any? { |issue| issue["kind"] == "display" && issue["reason"].include?("automatic daylight") }
    BoardMove::StagedImport.new(original, source: "club").resume!(apply: trial.approval, batch_size: 1)
    account = ArchiveIdentity.sole
    assert_equal 1, MoveReceipt.sole.retained("display")
    assert_not_includes account.display_settings_before_type_cast, "spanish"
    assert_equal "UTC+05:45", account.member.time_zone
    assert_equal "es-ES", account.member.locale
    refute account.member.show_online?
    refute account.member.login_allowed?
    assert_equal "UTC", other.reload.time_zone
    assert_nil profile(other)["imported_display"]

    code = account.issue!(owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
    # Packages made before inbox policies existed must stay private on claim.
    refute member.accepts_private_messages?
    assert_equal false, profile(member).fetch("receive_private_messages")
    assert_equal @legacy, profile(member)["imported_display"]
    assert_equal @legacy, exported(member, "initial")
    get member_path(member)
    assert_response :ok
    refute_includes response.body, "UTC+05:45"
    refute_includes response.body, "spanish"
    post session_path, params: { email: member.name, password: "correct horse battery staple" }
    get edit_profile_path
    assert_response :success
    assert_select "html[lang=es-ES]"
    assert_select "#member_receive_private_messages[checked]", count: 0
    assert_select "#member_time_zone option[selected]", text: "UTC+05:45"
    assert_includes response.body, "todo el año"
    patch profile_path, params: { member: { time_zone: "Madrid", theme: "midnight", receive_private_messages: "1" } }
    assert_response :see_other
    assert member.reload.accepts_private_messages?
    new_settings = exported(member, "new")
    assert_equal "Europe/Madrid", new_settings["zone"]
    assert_equal "midnight", new_settings["theme"]
    assert_equal "spanish", new_settings["language"]
    assert_equal "d-m-Y", new_settings["date_format"]
    assert_empty new_settings.slice("offset", "dst", "dst_active")
    patch profile_path, params: { member: { locale: "en-GB" } }
    assert_response :see_other
    changed = exported(member, "british")
    assert_equal "en-GB", changed["locale"]
    assert_empty changed.slice("language", "date_format", "time_format")
    AccountClosure.reapply!(member.reload, confirmation: member.name)
    refute ArchiveIdentity.exists?(member_id: member.id)
    assert_nil exported(member, "closed")
  end

  test "a native regional clock and RubyBoard appearance survive two imports, without reviving online visibility" do
    member = create_member(name: "Ana", time_zone: "Madrid", locale: "es-ES", theme: "midnight", avatar: "green", show_online: true)
    category = Category.create!(name: "Club")
    category.forums.create!(name: "Gallery").start_topic(member, "Paint", "Ochre")
    path = folder("source")
    assert_equal 1, BoardMove::Export.run(path).fetch("display")
    assert_not_includes path.join("records.jsonl").read, "show_online"
    %w[a b].each do |source|
      trial = BoardMove::Import.new(path, source: source)
      trial.run
      BoardMove::Import.new(path, source: source).run(apply: trial.approval)
      local = Member.find(ImportReference.find_by!(source: source, kind: "author", original_id: member.id).local_id)
      assert_not_equal member.id, local.id
      assert local.receive_private_messages?
      refute local.accepts_private_messages?
      assert_equal ["Madrid", "es-ES", "midnight", "green", false], local.values_at(:time_zone, :locale, :theme, :avatar, :show_online)
    end
  end

  test "unrecognized original languages and board-relative offsets are kept in the private package" do
    fields = { "engine" => "smf20", "relative_offset" => -30, "language" => "french", "time_format" => "%T" }
    path = write_display(fields)
    trial = BoardMove::Import.new(path, source: "club")
    trial.run
    assert_equal 2, trial.issues.count { |entry| entry["kind"] == "display" }
    BoardMove::Import.new(path, source: "club").run(apply: trial.approval)
    member = ArchiveIdentity.sole.member
    assert_equal ["UTC", "en"], member.values_at(:time_zone, :locale)
    assert_equal fields, exported(member, "unchanged")
  end

  test "a claimed member can adjust board notices while old delivery choices stay private and inert" do
    owner = create_member(name: "Host", role: "owner")
    other = create_member(name: "Indigo")
    settings = { "engine" => "smf21", "rules" => { "msg_mention" => 2, "announcements" => 1,
      "topic_notify" => 3, "msg_receive_body" => 1 }, "mention" => false, "reply" => true }
    source = write_display(@legacy.merge("alerts" => settings))
    trial = BoardMove::Import.new(source, source: "club")
    trial.run
    assert_empty ArchiveIdentity.all
    BoardMove::StagedImport.new(source, source: "club").resume!(apply: trial.approval, batch_size: 1)
    account = ArchiveIdentity.sole
    assert_not_includes account.display_settings_before_type_cast, "topic_notify"
    assert_equal 1, MoveReceipt.sole.alert_settings_count
    assert_equal 1, BoardMove::Inventory.report(source).fetch(:alert_settings)
    assert_not profile(other).key?("imported_display")
    assert_equal settings, exported(account.member, "disabled").fetch("alerts")
    code = account.issue!(owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
    assert_equal({ "mention" => false, "reply" => true, "new_topic" => true }, member.alert_choices)
    assert_equal settings, profile(member).fetch("imported_display").fetch("alerts")
    assert_equal member.alert_choices, profile(member).fetch("board_alerts")
    assert_equal "off", profile(member).fetch("alert_mail_frequency")
    assert_empty AlertMail.all

    post session_path, params: { email: member.name, password: "correct horse battery staple" }
    get alert_settings_path
    assert_select "#member_alert_on_mention[checked]", 0
    assert_select "#member_alert_on_reply[checked]", 1
    patch alert_settings_path, params: { member: { alert_on_mention: "1", alert_on_reply: "0", alert_on_new_topic: "0" } }
    assert_redirected_to alerts_path
    modified = exported(member, "updated")
    assert_equal settings.merge("mention" => true, "reply" => false, "new_topic" => false), modified["alerts"]
    assert_empty AlertMail.all
    assert_equal settings, profile(member).fetch("imported_display").fetch("alerts")
    AccountClosure.reapply!(member.reload, confirmation: member.name)
    assert_nil exported(member, "closed")
    assert_empty ArchiveIdentity.all
    assert_equal [false], member.reload.alert_choices.values.uniq
  end

  test "native account settings never let a package assign arbitrary options" do
    bad = [true, [], {}, { "engine" => "rubyboard", "rules" => { "mail" => 1 } },
      { "engine" => "phpbb33", "rules" => { "post_board" => 2 } },
      { "engine" => "smf21", "rules" => { "msg_mention" => "1" } },
      { "engine" => "smf21", "rules" => { "board_notify_5" => 1 } },
      { "engine" => "mybb18", "rules" => { "usergroup" => 4 } },
      { "engine" => "mybb18", "rules" => { "pmnotify" => 1 }, "reply" => 1 },
      { "engine" => "rubyboard", "rules" => {}, "mention" => false, "email" => true }]
    bad.each_with_index do |alerts, index|
      path = write_display(@legacy.merge("alerts" => alerts), name: "invalid-alerts-#{index}")
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "club").run }
    end
    assert_empty Member.all
    assert_empty AlertMail.all
  end

  test "an earlier inventory cannot claim it transferred alert settings based on a table name alone" do
    { "phpbb33" => ["user_notifications", "post_board"], "smf21" => ["user_alerts_prefs", "msg_mention"] }.each do |engine, (table, key)|
      old = BoardMove::Inventory.review(engine, { table => 5 }, {})
      assert_equal({ table => 5 }, old.fetch(:no_mapping))
      source = write_display({ "engine" => engine, "alerts" => { "engine" => engine, "rules" => { key => 1 } } }, name: engine)
      assert_equal 1, BoardMove::Inventory.report(source).fetch(:notification_rules)
      trial = BoardMove::Import.new(source, source: engine)
      trial.run
      BoardMove::Import.new(source, source: engine).run(apply: trial.approval)
      receipt = MoveReceipt.find_by!(source: engine)
      assert_equal 1, receipt.alert_settings_count
      assert_equal 1, receipt.outcomes.dig("display", "notification_rules")
      receipt.table_counts = { table => 5 }
      assert_equal({ table => 5 }, receipt.review.fetch(:partial_mapping))
    end
  end

  test "an inbox policy only accepts explicit boolean values from ordinary members" do
    assert BoardMove.receive_private_messages?("status" => "active", "receive_private_messages" => true)
    refute BoardMove.receive_private_messages?("status" => "active")
    refute BoardMove.receive_private_messages?("status" => "guest", "receive_private_messages" => true)
    [0, "0", "false", 1, nil].each do |raw|
      assert_raises(BoardMove::Invalid) { BoardMove.receive_private_messages?("receive_private_messages" => raw) }
    end
  end

  test "invalid, forged, duplicated or guest settings abort the transaction" do
    bad = [{ "role" => "owner" }, { "avatar" => "x" }, { "theme" => "malformed" }, { "locale" => "xx" },
      { "zone" => "../path" }, { "offset" => 34.0 }, { "dst" => 3 }, { "dst_active" => true },
      { "date_format" => "day\nmonth" }, { "show_online" => true }, { "language" => "a/b" }]
    bad.each_with_index do |details, index|
      path = write_display(@legacy.merge(details), name: "bad#{index}")
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "club").run }
    end
    [{ guest: true }, { wrong: true }, { duplicate: true }].each_with_index do |args, index|
      path = write_display(@legacy, name: "invalid#{index}", **args)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "club").run }
    end
    assert_empty ArchiveIdentity.all
    assert_empty Member.all
    assert_empty ImportReference.all
  end

  private

  def folder(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def profile(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(file.read) { |zip| return JSON.parse(zip.read("profile.json")) }
  ensure
    file&.close
  end

  def exported(member, name)
    path = folder(name)
    BoardMove::Export.run(path)
    result = nil
    BoardMove::Package.new(path).each do |row|
      result = row["settings"] if row["type"] == "display" && row["member"] == member.id
    end
    result
  end

  def write_display(fields, name: "incoming", wrong: false, guest: false, duplicate: false)
    path = folder(name)
    stamp = Time.utc(2025, 6, 1, 23, 55).to_i
    BoardMove::Package.new(path).write(fields.fetch("engine")) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, fields.fetch("engine"))
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 17, name: "Marta", time: stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: guest ? "guest" : "active")
      (duplicate ? 2 : 1).times { out.add("display", member: wrong ? 19 : 17, settings: fields) }
    end
    path
  end
end
