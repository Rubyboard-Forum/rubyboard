#!/usr/bin/env ruby
# Use stock synthetic installer tables as a read-only template. The selected
# schema's copies, all fixture accounts and notification writes are disposable.
# DISPOSABLE_TEST=yes PREFIX=rb_smf_alerts_ TEMPLATE_PREFIX=smfx217_ \
#   ruby test/ops/smf_alert_settings.rb smf21
require "set"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/smf_alert_settings"
require_relative "../../lib/board_move/native_display"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/package"

abort "Choose a disposable synthetic schema" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21].include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,28}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only synthetic lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
limited = BoardTransfer::Database.new(connection, "#{prefix}limited_")
# limited_ is deliberately part of the scratch namespace, never the template.
abort "Choose unused scratch prefixes" unless db.table_names.empty? && limited.table_names.empty?
smf = BoardMove::SmfAlertSettings
legacy = engine == "smf20"

def check(value, error)
  raise error unless value
end

tag = "a" * 12
invalid = ["topic_notify_101", "board_notify_202", "MSG_MENTION", "unknown_custom"]
invalid.each { |key| check(!smf.valid_rules?(engine, { key => 1 }), "An arbitrary rule name was accepted") }
check(!smf.valid_rules?(engine, { (legacy ? "notify_types" : "msg_notify_type") => "1" }), "Noninteger rule accepted")
check(!smf.valid_rules?(engine, { (legacy ? "notify_types" : "msg_notify_type") => 9 }), "Out-of-range rule accepted")
check(smf.valid_rules?(engine, {}), "Valid empty rule map rejected")
created, limited_created = [], []
begin
  tables = legacy ? %w[members themes settings] : %w[members user_alerts_prefs settings]
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}settings SELECT * FROM #{template}settings") if table == "settings"
  end
  # Copy only the installer's actual modern alert defaults, never any account.
  unless legacy
    db.query("INSERT INTO {prefix}user_alerts_prefs SELECT * FROM #{template}user_alerts_prefs WHERE id_member=0")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  original_stock = tables.to_h { |table| [table, db.query("SELECT * FROM {prefix}#{table}").rows] }
  db.snapshot(write: true, commit: false) do
    accounts = BoardMove::NativeAccounts.new(db, engine, "a" * 64)
    (1..12).each do |original|
      accounts.add("id" => original, "name" => "Fixture#{original}", "time" => 1_600_000_000 + original, "status" => "active", "signature" => "")
    end
    witnesses = accounts.ids
    member = ->(id) { witnesses.fetch(id) }
    issues = []
    report = ->(*args) { issues << args }
    native_reader = smf.new(db, engine)
    writer = smf.new(db, engine, tag: tag)
    read_accounts = lambda do |*ordinals|
      ids = ordinals.map { |original| member.call(original) }.to_set
      native_reader.read(members: ids, issue: report).to_h
    end
    unchanged = -> { db.query("SELECT id_member,email_address,member_name,date_registered,is_activated,id_group,id_post_group,additional_groups,instant_messages,unread_messages FROM {prefix}members ORDER BY id_member").rows }
    identity = unchanged.call
    portable = { "engine" => "rubyboard", "rules" => {}, "reply" => true, "new_topic" => false, "mention" => false }
    if legacy
      db.update("members", "id_member", member.call(1), notify_announcements: 1, notify_regularity: 3, notify_send_body: 1, notify_types: 2, pm_email_notify: 2)
      db.update("members", "id_member", member.call(2), notify_announcements: 0, notify_regularity: 0, notify_send_body: 0, notify_types: 1, pm_email_notify: 1)
      db.update("members", "id_member", member.call(3), notify_types: 9)
      db.insert("themes", id_member: -1, id_theme: 1, variable: "auto_notify", value: "1")
      db.insert("themes", id_member: member.call(1), id_theme: 1, variable: "auto_notify", value: "0")
      db.insert("themes", id_member: member.call(3), id_theme: 1, variable: "auto_notify", value: "0")
      db.insert("themes", id_member: member.call(3), id_theme: 2, variable: "auto_notify", value: "1")
      source = read_accounts.call(1, 2, 3)
      expected_first = { "notify_announcements" => 1, "notify_regularity" => 3, "notify_send_body" => 1,
        "notify_types" => 2, "pm_email_notify" => 2, "auto_notify" => 0 }
      expected_second = { "notify_announcements" => 0, "notify_regularity" => 0, "notify_send_body" => 0,
        "notify_types" => 1, "pm_email_notify" => 1, "auto_notify" => 1 }
      check(source.fetch(member.call(1)) == { "engine" => engine, "rules" => expected_first } &&
        source.fetch(member.call(2)) == { "engine" => engine, "rules" => expected_second }, "Legacy individual/inherited notification rules changed")
      check(!source.fetch(member.call(3))["rules"].key?("notify_types") && !source.fetch(member.call(3))["rules"].key?("auto_notify"), "Malformed or theme-specific rule fabricated")
      check(issues.count { |kind, id, _| kind == "alerts" && id == member.call(3) } >= 2, "Malformed legacy rules not reviewed")
      check(writer.write(member: member.call(4), fields: source.fetch(member.call(1)), issue: report), "Legacy source restoration failed")
      check(writer.write(member: member.call(5), fields: portable, issue: report), "Legacy cross-family safe transport failed")
      got = read_accounts.call(4, 5)
      desired = { "engine" => engine, "rules" => smf::LEGACY_SILENT.merge("auto_notify" => 0) }
      check(got.values == [desired, desired], "Legacy destination restored outbound transport or in-app claim")
      check(issues.any? { |_, id, reason| id == member.call(5) && reason.include?("no stock in-app") }, "Legacy unsupported mapped alerts lacked issue")
      db.update("members", "id_member", member.call(6), notify_types: 3)
      db.insert("themes", id_member: member.call(7), id_theme: 1, variable: "auto_notify", value: "1")
    else
      defaults = db.query("SELECT alert_pref,alert_value FROM {prefix}user_alerts_prefs WHERE id_member=0").rows.to_h
      check(defaults["topic_notify"] == 1 && defaults["board_notify"] == 1 && defaults["msg_mention"] == 1, "Expected actual stock SMF alert defaults")
      seed = ->(ordinal, rules) { rules.each { |name, value| db.insert("user_alerts_prefs", id_member: member.call(ordinal), alert_pref: name, alert_value: value) } }
      seed.call(1, { "topic_notify" => 3, "board_notify" => 2, "msg_mention" => 3, "msg_notify_pref" => 2,
        "msg_notify_type" => 2, "birthday" => 3, "msg_quote" => 2, "warn_any" => 3, "buddy_request" => 0,
        "announcements" => 1, "pm_new" => 2, "pm_reply" => 3, "pm_notify" => 2, "msg_receive_body" => 1, "msg_auto_notify" => 1 })
      seed.call(3, { "msg_notify_pref" => 3, "topic_notify" => 3, "board_notify" => 3 })
      seed.call(4, { "msg_notify_type" => 4 })
      seed.call(6, { "msg_notify_pref" => 99, "topic_notify" => 3, "topic_notify_1000" => 3 })
      seed.call(7, { "board_notify_1000" => 3 })
      seed.call(11, { "topic_notify_2000" => 3 })
      source = read_accounts.call(1, 2, 3, 4, 6)
      check(source.fetch(member.call(1)).values_at("reply", "new_topic", "mention") == [true, false, true], "SMF transport bit or reply/board mapping changed")
      check(source.fetch(member.call(2))["rules"] == defaults && source.fetch(member.call(2)).values_at("reply", "new_topic", "mention") == [true, true, true], "Real member-zero defaults not inherited")
      [3, 4].each { |ordinal| check(source.fetch(member.call(ordinal)).values_at("reply", "new_topic", "mention") == [false, false, true], "Digest or disabled activity misclassified as in-app") }
      bad = source.fetch(member.call(6))
      check(!bad.key?("reply") && !bad.fetch("rules").key?("msg_notify_pref") && !bad.fetch("rules").key?("topic_notify_1000"), "Malformed overrides fell back to defaults or content IDs exported")
      check(issues.count { |_, id, _| id == member.call(6) } >= 2 && issues.none? { |_, id, _| id == member.call(11) }, "Incorrect malformed or out-of-scope issue")
      # Target 5 is completely fresh, target 8 has portable-only settings.
      check(writer.write(member: member.call(5), fields: source.fetch(member.call(1)), issue: report), "SMF same-family alert restoration failed")
      check(writer.write(member: member.call(8), fields: portable, issue: report), "SMF cross-family in-app restoration failed")
      returned = read_accounts.call(5, 8)
      same = returned.fetch(member.call(5))
      check(same.values_at("reply", "new_topic", "mention") == [true, false, true], "Same-family in-app alert choices changed")
      check(same.fetch("rules").values_at("birthday", "msg_quote", "warn_any", "buddy_request", "msg_notify_pref", "msg_notify_type") == [1, 0, 1, 0, 2, 2], "Same-family alert mask, timing or safe static rule changed")
      check(returned.fetch(member.call(8)).values_at("reply", "new_topic", "mention") == [true, false, false], "Portable alert choices changed")
      returned.each_value do |fields|
        rules = fields.fetch("rules")
        check((smf::MASKS + smf::PM_MASKS).all? { |key| (rules.fetch(key) & 2).zero? } &&
          rules.values_at("announcements", "pm_new", "pm_reply", "msg_receive_body", "msg_auto_notify") == [0, 0, 0, 0, 0] &&
          [0, 1, 2].include?(rules["msg_notify_pref"]), "Destination enabled email, automatic notification or digest transport")
      end
      verify_defaults = db.query("SELECT alert_pref,alert_value FROM {prefix}user_alerts_prefs WHERE id_member=0").rows.to_h
      check(verify_defaults == defaults, "Member zero defaults were changed globally")
      check(db.query("SELECT COUNT(*) FROM {prefix}user_alerts_prefs WHERE id_member IN (#{member.call(5)},#{member.call(8)}) AND (alert_pref LIKE 'topic_notify_%' OR alert_pref LIKE 'board_notify_%')").rows == [[0]], "Old content IDs restored")
      # Unsupported global per-content defaults can override the member's
      # ordinary bitmask and deliver email. Keep watched delivery silent
      # without assigning any old board/topic IDs or modifying the default.
      db.insert("user_alerts_prefs", id_member: 0, alert_pref: "topic_notify_3000", alert_value: 3)
      check(writer.write(member: member.call(12), fields: portable, issue: report), "Safe handling of ambiguous global default failed")
      guarded = read_accounts.call(12).fetch(member.call(12))
      check(guarded["reply"] == false && guarded["new_topic"] == false && guarded.dig("rules", "msg_notify_pref") == 0 &&
        db.query("SELECT alert_value FROM {prefix}user_alerts_prefs WHERE id_member=0 AND alert_pref='topic_notify_3000'").rows == [[3]] &&
        db.query("SELECT COUNT(*) FROM {prefix}user_alerts_prefs WHERE id_member=#{member.call(12)} AND alert_pref='topic_notify_3000'").rows == [[0]],
        "Inherited per-topic preference could enable watched email or was rewritten")
    end
    check(unchanged.call == identity, "Alert changes touched account identity, activation, grants or inbox counters")
    # Existing custom settings (legacy columns/theme or modern preference
    # rows) cannot be overwritten even on an otherwise disabled placeholder.
    [6, 7].each do |ordinal|
      check(!writer.write(member: member.call(ordinal), fields: portable, issue: report), "Existing account settings overwritten")
    end
    db.update("members", "id_member", member.call(9), email_address: "other@example.invalid")
    db.update("members", "id_member", member.call(10), is_activated: 1)
    [9, 10].each { |ordinal| check(!writer.write(member: member.call(ordinal), fields: portable, issue: report), "Wrong native account accepted") }
    repeated = legacy ? member.call(4) : member.call(5)
    check(!writer.write(member: repeated, fields: portable, issue: report), "Repeated adapter restoration accepted")
    check(!smf.new(db, engine).write(member: member.call(9), fields: portable, issue: report), "Missing destination import tag accepted")
    check(!writer.write(member: member.call(9), fields: { "engine" => engine, "rules" => { "topic_notify_111" => 3 } }, issue: report), "Dynamic source key restored")
  end
  tables.each do |table|
    check(db.query("SELECT * FROM {prefix}#{table}").rows == original_stock.fetch(table), "Synthetic alert rows escaped rollback")
  end
  # Exercise the actual NativeDisplay writer, protected companion and
  # reader. The exact source values must win until a native member edits them.
  old_key, old_root = ENV.values_at("HISTORY_KEY_FILE", "MEDIA_ROOT")
  begin
    Dir.mktmpdir("smf-alert-return-") do |tmp|
      root = Pathname.new(tmp).realpath
      key = root.join("history.key")
      BoardMove::HistoryCipher.generate(key)
      ENV["HISTORY_KEY_FILE"], ENV["MEDIA_ROOT"] = key.to_s, root.join("media").tap { |dir| dir.mkdir(0o700) }.to_s
      create_package = lambda do |path, &body|
        BoardMove::Package.new(path.tap { |dir| dir.mkdir(0o700) }).tap do |package|
          package.write("rubyboard") do |out|
            BoardTransfer.new_file(out.discussions) do |file|
              writer = BoardTransfer::Writer.new(file, "rubyboard")
              writer.add("forum", id: 1, name: "Alert fixture")
              writer.finish
            end
            body.call(out)
          end
        end
      end
      original = if legacy
        { "engine" => engine, "rules" => { "notify_announcements" => 1, "notify_regularity" => 3,
          "notify_send_body" => 1, "notify_types" => 2, "pm_email_notify" => 2, "auto_notify" => 1 } }
      else
        { "engine" => engine, "rules" => { "topic_notify" => 3, "board_notify" => 2, "msg_mention" => 3,
          "msg_notify_pref" => 2, "msg_notify_type" => 2, "pm_new" => 2, "announcements" => 1, "birthday" => 3 },
          "reply" => true, "new_topic" => false, "mention" => true }
      end
      portable = { "engine" => "rubyboard", "rules" => {}, "reply" => true, "new_topic" => false, "mention" => true }
      input = create_package.call(root.join("input")) do |out|
        [[1, original], [2, portable]].each do |id, alerts|
          out.add("display", member: id, settings: { "engine" => alerts.fetch("engine"), "alerts" => alerts })
        end
      end
      cipher = BoardMove::HistoryCipher.load!(key)
      BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
      created << "rubyboard_history"
      db = BoardTransfer::Database.new(connection, prefix)
      db.snapshot(write: true, commit: false) do
        issues = []
        report = ->(*args) { issues << args }
        accounts = BoardMove::NativeAccounts.new(db, engine, input.approval)
        %w[ArchiveA ArchiveB].each_with_index do |name, index|
          accounts.add("id" => index + 1, "name" => name, "time" => 1_600_000_100 + index, "status" => "active", "signature" => "")
        end
        history = BoardMove::NativeHistory.new(db, engine, input)
        history.prepare
        BoardMove::NativeDisplay.new(db, engine, issue: report).apply(input, accounts: accounts, history: history)
        history.finish
        saved = {}
        BoardMove::NativeHistoryStore.new(db, engine, cipher).read do |row|
          saved[row.fetch("member")] = row.fetch("data") if row["kind"] == "member_display"
        end
        first, second = accounts.ids.values_at(1, 2)
        check(saved.keys.sort == [first, second].sort, "Exact original alert preferences were not preserved in encrypted history")
        read_return = lambda do |name|
          output = create_package.call(root.join(name)) do |out|
            BoardMove::NativeDisplay.new(db, engine, issue: report).export(out, members: Set[first, second], saved: saved)
          end
          result = {}
          output.each { |row| result[row.fetch("member")] = row.fetch("settings").fetch("alerts") if row["type"] == "display" }
          result
        end
        expected = { first => original, second => portable }
        check(read_return.call("before-edit") == expected, "Protected alert preferences did not return exactly")
        if legacy
          db.update("members", "id_member", first, notify_types: 3)
          edited = original.merge("rules" => original.fetch("rules").merge("notify_types" => 3))
        else
          db.query("UPDATE {prefix}user_alerts_prefs SET alert_value=0 WHERE id_member=#{first} AND alert_pref='msg_mention'")
          edited = original.merge("mention" => false, "rules" => original.fetch("rules").merge("msg_mention" => 0))
        end
        changed = read_return.call("after-edit")
        check(changed == expected.merge(first => edited), "Native alert edit did not override only its original field")
        db.update("members", "id_member", first, date_registered: 1_600_000_101)
        live = smf.new(db, engine).read(members: Set[first], issue: report).to_h.fetch(first)
        check(read_return.call("reallocated") == expected.merge(first => live), "Reallocated native account reused protected alert preferences")
        check(issues.any? { |kind, id, reason| kind == "display" && id == first && reason.include?("changed") }, "Native alert edits were not reviewed")
      end
    end
  ensure
    ENV["HISTORY_KEY_FILE"], ENV["MEDIA_ROOT"] = old_key, old_root
  end
  # A separate limited schema has no native alert transport table or only a
  # single legacy member column. Reads must not invent defaults; writes must
  # fail without introducing settings or mutating identity.
  limited.query("CREATE TABLE {prefix}members (id_member INT PRIMARY KEY,is_activated INT,email_address VARCHAR(80),notify_announcements TINYINT DEFAULT 1) ENGINE=InnoDB")
  limited_created << "members"
  limited = BoardTransfer::Database.new(connection, "#{prefix}limited_")
  limited.snapshot(write: true, commit: false) do
    limited.insert("members", id_member: 1, is_activated: 10, email_address: "rb-#{tag}-1@example.invalid")
    adapter = smf.new(limited, engine, tag: tag)
    warnings = []
    report = ->(*args) { warnings << args }
    rows = adapter.read(members: Set[1], issue: report).to_h
    check(rows == (legacy ? { 1 => { "engine" => engine, "rules" => { "notify_announcements" => 1 } } } : {}), "Limited schema fabricated alert defaults")
    check(!adapter.write(member: 1, fields: { "engine" => "rubyboard", "rules" => {}, "reply" => true }, issue: report) && warnings.any?, "Incomplete alert schema accepted a write silently")
    check(limited.query("SELECT is_activated,notify_announcements FROM {prefix}members WHERE id_member=1").rows == [[10, 1]], "Incomplete schema changed")
  end
  puts "#{engine}: stock alert transport rules, inherited and explicit settings, safe in-app mapping, no mail or account changes, dynamic rule omission, reused account checks, limited schema, encrypted NativeDisplay return/edit precedence and rollback"
ensure
  limited_created.reverse_each { |table| limited.query("DROP TABLE {prefix}#{table}") }
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
