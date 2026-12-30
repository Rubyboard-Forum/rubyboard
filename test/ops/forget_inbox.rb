#!/usr/bin/env ruby
# Use a fresh rb_forget41_* database on a local socket-only lab. The
# fixtures contain no actual member data, rules, messages or requests.
require "json"
require "open3"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"
require_relative "../../lib/board_move/protected_inbox"

abort "Choose a fresh synthetic inbox archive database" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Arb_forget41_[a-z0-9_]{1,30}\z/.match?(ENV.fetch("DB_NAME")) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
abort "Expected a fresh database" unless connection.query("SHOW TABLES").rows.empty?
cli = File.expand_path("../../bin/forum-move", __dir__)


def check(value, error)
  raise error unless value
end

def identity(id) = Digest::SHA256.hexdigest("Synthetic account #{id}")

def inbox(engine, source:, kind:, catalog:, id:, member:, peer: nil, fields:)
  row = { "type" => "inbox_record", "engine" => source, "kind" => kind, "catalog" => catalog, "origin_id" => id,
    "member" => member, "fields" => fields }
  row["peer"] = peer unless peer.nil?
  BoardMove::ProtectedInbox.build(row, engine: engine, member: member, peer: peer, owner: identity(member), target: peer && identity(peer))
end

def native_fixture(db, engine)
  if engine.start_with?("smf")
    db.query("CREATE TABLE {prefix}members (id_member INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}pm_rules (id_rule INT PRIMARY KEY, id_member INT, rule_name VARCHAR(100)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}personal_messages (id_pm INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    [42, 43, 44].each do |id|
      db.insert("members", id_member: id, label: "Synthetic native account")
      db.insert("pm_rules", id_rule: id, id_member: id, rule_name: "Synthetic live rule")
      db.insert("personal_messages", id_pm: id, label: "Synthetic native message")
    end
    { "members" => "id_member", "pm_rules" => "id_rule", "personal_messages" => "id_pm" }
  elsif engine == "mybb18"
    db.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}buddyrequests (id INT PRIMARY KEY, uid INT, touid INT, `date` INT) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}privatemessages (pmid INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    [42, 43, 44].each do |id|
      db.insert("users", uid: id, label: "Synthetic native account")
      db.insert("buddyrequests", id: id, uid: id, touid: id == 42 ? 43 : 42, date: 1_700_000_000)
      db.insert("privatemessages", pmid: id, label: "Synthetic native message")
    end
    { "users" => "uid", "buddyrequests" => "id", "privatemessages" => "pmid" }
  else
    db.query("CREATE TABLE {prefix}users (user_id INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}privmsgs_rules (rule_id INT PRIMARY KEY, user_id INT, rule_user_id INT, rule_string VARCHAR(100)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}privmsgs (msg_id INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    [42, 43, 44].each do |id|
      db.insert("users", user_id: id, label: "Synthetic native account")
      db.insert("privmsgs_rules", rule_id: id, user_id: id, rule_user_id: 42, rule_string: "Synthetic live rule")
      db.insert("privmsgs", msg_id: id, label: "Synthetic native message")
    end
    { "users" => "user_id", "privmsgs_rules" => "rule_id", "privmsgs" => "msg_id" }
  end
end

begin
  BoardMove::ENGINES.each_with_index do |engine, index|
    prefix = "inbox#{index}_"
    db = BoardTransfer::Database.new(connection, prefix)
    tables = native_fixture(db, engine)
    native = -> { tables.map { |table, column| db.query("SELECT * FROM {prefix}#{table} ORDER BY #{column}").rows } }
    untouched = native.call
    Dir.mktmpdir("forget-inbox-") do |dir|
      key, wrong = %w[history wrong].map { |file| File.join(File.realpath(dir), file) }
      [key, wrong].each { |file| BoardMove::HistoryCipher.generate(file) }
      catalogs = 7.times.map { SecureRandom.hex(16) }
      now = Time.now.to_i
      run = lambda do |verb, member: nil, apply: nil, offline: "yes", history_key: key, profile: engine, test_prefix: prefix, draft_owner: nil, reject: nil|
        env = { "OFFLINE_COPY" => offline, "INBOX_MEMBER" => member, "APPLY" => apply, "PREFIX" => test_prefix,
          "MEDIA_ROOT" => nil, "HISTORY_KEY_FILE" => nil, "PRESERVE_DRAFTS" => nil, "DRAFT_OWNER" => draft_owner }
        output, error, status = Open3.capture3(env, cli, verb, profile, history_key)
        private_markers = ["Synthetic", "example.invalid", key, wrong, *catalogs, identity(42), identity(43), identity(44)]
        check(private_markers.none? { |text| (output + error).include?(text) }, "Protected identity, content or key path appeared in CLI output")
        if reject
          check(!status.success? && output.empty? && reject.match?(error), "Expected a specific refusal for #{verb}: #{error}")
        else
          check(status.success? && error.empty?, "Unexpected CLI failure for #{verb}: #{error}")
        end
        output
      end
      run.call("prepare-history")
      db = BoardTransfer::Database.new(connection, prefix)
      cipher = BoardMove::HistoryCipher.load!(key)
      build = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
      seals = -> { db.query("SELECT seq,SHA2(entry,256),OCTET_LENGTH(entry) FROM {prefix}rubyboard_history ORDER BY seq").rows }
      php_fields = { "rule_check" => 1, "rule_connection" => 2, "rule_string" => "Synthetic private predicate", "rule_user_id" => 42,
        "rule_group_id" => 3, "rule_action" => 4, "rule_folder_id" => -2, "user_message_rules" => 1 }
      smf_fields = { "rule_name" => "Synthetic private rule", "criteria" => "Synthetic opaque serialized\0" + "雨" * 21_830,
        "actions" => "a" * 65_535, "delete_pm" => 255, "is_or" => 1 }
      # Keep exact source fields and same original IDs across catalogs; only
      # the mapped member and peer are native erasure references.
      rule_a = inbox(engine, source: "phpbb33", kind: "rule", catalog: catalogs[0], id: 42, member: 42, fields: php_fields)
      rule_b = inbox(engine, source: "smf20", kind: "rule", catalog: catalogs[1], id: 42, member: 42, fields: smf_fields)
      request_a = inbox(engine, source: "mybb18", kind: "buddy_request", catalog: catalogs[2], id: 42, member: 42, peer: 43, fields: { "date" => now - 60 })
      request_b = inbox(engine, source: "mybb18", kind: "buddy_request", catalog: catalogs[2], id: 43, member: 44, peer: 42, fields: { "date" => 0 })
      another_rule = inbox(engine, source: "phpbb31", kind: "rule", catalog: catalogs[3], id: 42, member: 43, fields: php_fields)
      another_smf = inbox(engine, source: "smf21", kind: "rule", catalog: catalogs[4], id: 42, member: 43,
        fields: smf_fields.merge("criteria" => '[{"t":"mid","v":42}]', "actions" => "[]"))
      another_request = inbox(engine, source: "mybb18", kind: "buddy_request", catalog: catalogs[2], id: 44, member: 43, peer: 44, fields: { "date" => now - 1 })
      contact = BoardMove::HistoryRecord.build({ "kind" => "member_contact", "table" => "member_contacts", "id" => 42, "member" => 43, "time" => now,
        "data" => { "peer" => 42, "added" => now - 100, "ignored" => false, "installed" => true, "owner" => identity(43),
          "target" => identity(42), "snapshot" => "c" * 64 } }, engine: engine, origin: catalogs[5])
      draft = { "type" => "draft", "id" => 42, "member" => 42, "forum" => 10, "topic" => 0, "time" => now - 30,
        "subject" => "Synthetic unrelated forum draft", "body" => "Synthetic private unposted text \x01" * 12_000, "markup" => "bbcode" }
      draft_rows = BoardMove::ProtectedDraft.each_record(engine: engine, origin: catalogs[5], row: draft,
        member: 42, signature: "e" * 64).to_a
      bytes = Random.new(41).bytes(BoardMove::ProtectedDraft::PART_BYTES + 3)
      upload_rows = BoardMove::ProtectedDraft.each_record(engine: engine, origin: catalogs[5],
        row: { "type" => "draft_file", "id" => 42, "draft" => 42, "time" => now - 20, "name" => "Synthetic unrelated upload", "released" => false },
        bytes: bytes, member: 42, signature: "e" * 64).to_a
      warning = ->(id) { BoardMove::HistoryRecord.build({ "kind" => "warning", "table" => "warnings", "id" => id, "member" => 42, "time" => now,
        "data" => { "reason" => "Synthetic unrelated staff history", "peer" => 42 } }, engine: engine, origin: catalogs[6]) }
      expired = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "report_evidences", "id" => 42, "member" => 42,
        "time" => now - 60, "expires" => now - 1, "data" => { "note" => "Synthetic expired evidence", "peer" => 42 } }, engine: "rubyboard", origin: catalogs[6])
      unrelated = [contact, *draft_rows, *upload_rows, *50.upto(65).map { |id| warning.call(id) }, expired]
      original = [rule_a, contact, another_rule, *draft_rows, rule_b, request_a, another_smf, *upload_rows, *unrelated.drop(1 + draft_rows.size + upload_rows.size), request_b, another_request]
      removed = [rule_a, rule_b, request_a, request_b]
      remaining_inbox = [another_rule, another_smf, another_request]
      append = lambda do |records|
        db.snapshot(write: true, commit: true) do
          store = build.call.read(writing: true)
          records.each { |row| store.append(row) }
          store.finish
        end
      end
      append.call(original)
      check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history WHERE INSTR(entry,'Synthetic')>0").rows == [[0]], "Private fields were stored in plaintext")
      verify = lambda do |expected|
        rows = []
        db.snapshot { build.call.read { |row| rows << row } }
        counts = expected.map { |row| BoardMove::HistoryRecord.expired?(row) ? "expired" : row.fetch("kind") }.tally
        check(rows == expected && JSON.parse(run.call("check-history")) == { "history" => counts }, "Unrelated sealed history or its order changed")
        check(native.call == untouched, "Native inbox data changed")
      end
      refuse = lambda do |member, reason, **options|
        before = seals.call
        run.call("forget-inbox", member: member, reject: reason, **options)
        check(seals.call == before && native.call == untouched, "Refused erasure changed existing rows")
      end
      trial = lambda do |member, count|
        before = seals.call
        output = run.call("forget-inbox", member: member)
        check(JSON.parse(output.lines.first) == { "inbox_records" => count } && seals.call == before && native.call == untouched, "Trial changed rows or incorrect count")
        output[/Rolled back\..*APPLY=([a-f0-9]{64})\s*\z/, 1] || raise("Missing review digest")
      end
      commit = lambda do |member, approval, count|
        output = run.call("forget-inbox", member: member, apply: approval)
        check(JSON.parse(output.lines.first) == { "inbox_records" => count } && output.include?("Selected protected inbox records removed.") && !output.include?("APPLY="), "Incorrect confirmed removal response")
      end
      verify.call(original)
      refuse.call("42", /OFFLINE_COPY=yes/, offline: nil)
      [nil, "", "0", "-1", "042", "42.0", "42:43", "42,43", " 42", "42 ", "all", "ALL", (2**63).to_s].each do |bad|
        refuse.call(bad, /INBOX_MEMBER/)
      end
      refuse.call("42", /History key|historical record/i, history_key: wrong)
      File.chmod(0o644, wrong)
      refuse.call("42", /private history key/i, history_key: wrong)
      File.chmod(0o600, wrong)
      wrong_engine = (BoardMove::ENGINES - [engine]).first
      refuse.call("42", /History key|historical record/i, profile: wrong_engine)
      approval = trial.call("42", removed.size)
      other_approval = trial.call("43", 4) # three unrelated plus 42->43 request
      check(approval == trial.call("42", removed.size) && approval != other_approval, "Unstable or owner-independent approval")
      refuse.call("42", /Changed archive|Rehearse again/i, apply: "0" * 64)
      refuse.call("43", /Changed archive|Rehearse again/i, apply: approval)
      draft_trial = run.call("forget-drafts", draft_owner: "42")
      draft_approval = draft_trial[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing unrelated action approval")
      refuse.call("42", /Changed archive|Rehearse again/i, apply: draft_approval)
      # Any archive change invalidates an earlier approval, even when it
      # appends a different record kind outside the removal selection.
      catalogs << SecureRandom.hex(16)
      extra = warning.call(90).merge("origin" => catalogs.last)
      append.call([extra])
      original << extra
      refuse.call("42", /Rehearse again/, apply: approval)
      refuse.call("43", /Rehearse again/, apply: other_approval)
      approval = trial.call("42", removed.size)
      # Corrupt one authenticated record after the dry run. The eraser must
      # roll back without rewriting the corrupted or healthy entries.
      last = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq DESC LIMIT 1").rows.first
      db.update("rubyboard_history", "seq", last.first, entry: "Not historical ciphertext")
      refuse.call("42", /History|historical/i, apply: approval)
      db.update("rubyboard_history", "seq", last.first, entry: last.last)
      verify.call(original)
      commit.call("42", approval, removed.size)
      expected = original - removed
      verify.call(expected)
      refuse.call("42", /No protected inbox records|Rehearse again/i, apply: approval)
      refuse.call("42", /No protected inbox records/)
      refuse.call("99", /No protected inbox records/)
      # Owner 43's raw predicates contain 42. They survived 42's removal;
      # their own explicit erasure now removes only that owner's records
      # and the requests in which that account is the mapped peer.
      commit.call("43", trial.call("43", remaining_inbox.size), remaining_inbox.size)
      expected -= remaining_inbox
      check(expected == [*unrelated, extra], "Wrong preserved record identity")
      verify.call(expected)
      # A duplicate original source key violates the same uniqueness
      # invariant as an ordinary protected inbox transfer. Do not repair
      # malformed history by deleting only one of the duplicates.
      baseline = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
      catalogs << SecureRandom.hex(16)
      duplicate_a = inbox(engine, source: "mybb18", kind: "buddy_request", catalog: catalogs.last, id: 99,
        member: 43, peer: 42, fields: { "date" => now })
      duplicate_b = inbox(engine, source: "mybb18", kind: "buddy_request", catalog: catalogs.last, id: 99,
        member: 43, peer: 44, fields: { "date" => now })
      append.call([duplicate_a, duplicate_b])
      refuse.call("42", /Duplicate protected inbox record/)
      verify.call(expected + [duplicate_a, duplicate_b])
      # Restore only this deliberately corrupted synthetic fixture so the
      # foreign-profile refusal below can be tested independently.
      db.snapshot(write: true, commit: true) do
        db.query("DELETE FROM {prefix}rubyboard_history WHERE seq>#{baseline.last.first}")
        db.update("rubyboard_history", "seq", 0, entry: baseline.first.last)
      end
      verify.call(expected)
      # Authenticated foreign-profile inbox records are an invalid native
      # archive even if the native account numbers happen to match.
      catalogs << SecureRandom.hex(16)
      mismatched = inbox(wrong_engine, source: "mybb18", kind: "buddy_request", catalog: catalogs.last, id: 99,
        member: 43, peer: 42, fields: { "date" => now })
      append.call([mismatched])
      refuse.call("42", /Mismatched native inbox archive/)
      verify.call(expected + [mismatched])
      puts "#{engine}: owner and peer selection, opaque raw references, isolated native data, complete stream validation, duplicate conflict, expired unrelated evidence, wrong key/profile/action/member, stale approval, replay and privacy passed"
    end
  end
ensure
  connection.close
end
