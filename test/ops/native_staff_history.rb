#!/usr/bin/env ruby
# Synthetic socket-only MariaDB. Creates and drops only its own scratch database.
require "tmpdir"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/history_comparison"

STAMP = 1_608_000_000
MARK = "Private historical mark ü <tag>".freeze
SAFE_ARGS = 'a:2:{i:0;i:3;i:1;s:8:"Old club";}'.freeze

# Stock MyBB 1.8.41 columns including those that must never travel. These
# disposable tables use InnoDB so rollback can be checked in the same lab.
def staff_tables(db)
  db.query(<<~SQL)
    CREATE TABLE {prefix}adminlog (
      uid int unsigned NOT NULL DEFAULT 0, ipaddress varbinary(16) NOT NULL DEFAULT '',
      dateline int unsigned NOT NULL DEFAULT 0, module varchar(50) NOT NULL DEFAULT '',
      action varchar(50) NOT NULL DEFAULT '', data text NOT NULL, KEY(uid)
    ) ENGINE=InnoDB
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}promotionlogs (
      plid int unsigned NOT NULL AUTO_INCREMENT PRIMARY KEY, pid int unsigned NOT NULL DEFAULT 0,
      uid int unsigned NOT NULL DEFAULT 0, oldusergroup varchar(200) NOT NULL DEFAULT '0',
      newusergroup smallint NOT NULL DEFAULT 0, dateline int unsigned NOT NULL DEFAULT 0,
      type varchar(9) NOT NULL DEFAULT 'primary'
    ) ENGINE=InnoDB
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}delayedmoderation (
      did int unsigned NOT NULL AUTO_INCREMENT PRIMARY KEY, type varchar(30) NOT NULL DEFAULT '',
      delaydateline int unsigned NOT NULL DEFAULT 0, uid int unsigned NOT NULL DEFAULT 0,
      fid smallint unsigned NOT NULL DEFAULT 0, tids text NOT NULL, dateline int unsigned NOT NULL DEFAULT 0,
      inputs text NOT NULL
    ) ENGINE=InnoDB
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}massemails (
      mid int unsigned NOT NULL AUTO_INCREMENT PRIMARY KEY, uid int unsigned NOT NULL DEFAULT 0,
      subject varchar(200) NOT NULL DEFAULT '', message text NOT NULL, htmlmessage text NOT NULL,
      type tinyint NOT NULL DEFAULT 0, format tinyint NOT NULL DEFAULT 0, dateline int unsigned NOT NULL DEFAULT 0,
      senddate int unsigned NOT NULL DEFAULT 0, status tinyint NOT NULL DEFAULT 0, sentcount int unsigned NOT NULL DEFAULT 0,
      totalcount int unsigned NOT NULL DEFAULT 0, conditions text NOT NULL, perpage smallint unsigned NOT NULL DEFAULT 50
    ) ENGINE=InnoDB
  SQL
end

def check(value, reason)
  raise reason unless value
end

def rejects(pattern)
  yield
  raise "Expected an invalid transfer to be rejected"
rescue BoardMove::Invalid => error
  raise unless pattern.match?(error.message)
end

def capture(db, engine, root, flag:, key:)
  ENV["PRESERVE_STAFF_HISTORY"] = flag
  ENV["HISTORY_KEY_FILE"] = key
  path = Dir.mktmpdir("transfer-", root)
  captured = nil
  issues = []
  db.snapshot do
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 1, name: "One")
        writer.finish
      end
      history = BoardMove::NativeHistory.new(db, engine, out)
      issue = lambda do |kind, id, reason|
        issues << [kind, id, reason]
        out.add("issue", kind: kind, id: id, reason: reason)
      end
      empty = Set.new
      history.export(members: empty, forums: empty, topics: empty, posts: empty, issue: issue)
      captured = history.staff_tables
    end
  end
  encrypted = File.read(File.join(path, "records.jsonl"))
  check(!encrypted.include?(MARK) && !encrypted.include?(SAFE_ARGS) && !encrypted.include?("192.0.2.1") && !encrypted.include?("2001:db8::1"), "Staff text appeared outside encrypted history")
  records = []
  BoardMove::Package.new(path).each { |entry| records << entry.fetch("record") if entry["type"] == "history" }
  [captured, records, issues, path]
end

abort "Use a synthetic socket-only lab" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Networking must be disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_staff_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("staff-history") do |root|
    key = File.join(root, "history.key")
    BoardMove::HistoryCipher.generate(key)
    db = BoardTransfer::Database.new(conn, "source_")
    staff_tables(db)
    base = { uid: 42, dateline: STAMP, module: "forum-management", action: "edit", data: SAFE_ARGS }
    65.times { db.insert("adminlog", base) } # duplicated across more than two pages
    large = "\u00fc" * 32_000
    ["A", "B"].each { |tail| db.insert("adminlog", base.merge(data: large + tail)) }
    db.insert("adminlog", base.merge(module: "config-banning", data: "192.0.2.1"))
    db.insert("adminlog", base.merge(data: 'a:1:{i:0;s:11:"2001:db8::1";}'))
    db.insert("adminlog", base.merge(data: "password marker"))
    db.insert("adminlog", base.merge(module: "third-party", data: MARK))
    db.query("UPDATE {prefix}adminlog SET ipaddress=X'C0000201'")
    promotion = { plid: 4, pid: 0, uid: 99, oldusergroup: "2,7", newusergroup: -1, dateline: 0, type: "secondary" }
    db.insert("promotionlogs", promotion)
    action = { did: 9, type: "move", delaydateline: 4_294_967_295, uid: 42, fid: 65535,
      tids: "1,2,17", dateline: STAMP, inputs: SAFE_ARGS }
    db.insert("delayedmoderation", action)
    db.insert("delayedmoderation", action.merge(did: 10, inputs: "my_post_key omitted", tids: "192.0.2.1"))
    authored = { mid: 3, uid: 42, subject: "Old broadcast", message: "#{MARK}\r\n192.0.2.3", htmlmessage: "<article>#{MARK}</article>",
      type: 1, format: 2, dateline: STAMP }
    db.insert("massemails", authored.merge(senddate: 4_294_967_295, status: 1, sentcount: 19, totalcount: 20,
      conditions: "DO NOT retain recipient selection", perpage: 23))

    before = BoardMove::StaffHistory::TABLES.keys.to_h do |table|
      [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.first.first]
    end
    check(capture(db, "mybb18", root, flag: nil, key: key).first(3) == [[], [], []], "Staff records captured by default")
    check(capture(db, "mybb18", root, flag: "no", key: nil).first(3) == [[], [], []], "Opt-out ignored")
    rejects(/HISTORY_KEY_FILE/) { capture(db, "mybb18", root, flag: "yes", key: nil) }
    tables, rows, issues, original = capture(db, "mybb18", root, flag: "yes", key: key)
    check(tables.sort == before.keys.sort, "Missing staff table coverage")
    grouped = rows.group_by { |row| row.fetch("table") }
    check(grouped.transform_values(&:size) == before, "Staff count differs from source")
    check(rows.all? { |r| r["engine"] == "mybb18" && r["original"] == {} && r.slice(*BoardMove::HistoryRecord::LINKS).empty? }, "Improper remappable staff links")
    logs = grouped.fetch("adminlog")
    check(logs.map { |r| r["id"] } == (1..71).to_a, "No-PK rows did not retain unique ordinals")
    check(logs.count { |r| r.dig("data", "data") == SAFE_ARGS } == 65, "Duplicate admin rows lost")
    check(["A", "B"].all? { |tail| logs.any? { |r| r.dig("data", "data") == large + tail } }, "Long arguments changed")
    check(logs.count { |r| r.dig("data", "data").nil? } == 4, "Sensitive admin arguments not masked")
    check(logs.none? { |r| r["data"].key?("ipaddress") }, "Network metadata leaked")
    check(grouped["promotionlogs"].first["data"] == promotion.transform_keys(&:to_s), "Promotion history changed")
    check(grouped["delayedmoderation"].first["data"] == action.transform_keys(&:to_s), "Scheduled instructions changed")
    check(grouped["delayedmoderation"].last.dig("data", "inputs_omission") == "sensitive_marker", "Sensitive instruction not masked")
    check(grouped["delayedmoderation"].last.dig("data", "tids_omission") == "network_or_email_identifier", "Invalid target text not masked")
    check(grouped["massemails"].first["data"] == authored.transform_keys(&:to_s), "Broadcast content changed or scheduler fields leaked")
    check(issues.size == 6 && issues.all? { |kind, _id, _| kind == "staff_history" }, "Expected six masked-field notices")
    repeated = capture(db, "mybb18", root, flag: "yes", key: key)[1]
    check(repeated.map { |r| r.except("origin") } == rows.map { |r| r.except("origin") }, "Staff order changed on unchanged source")

    BoardMove::ENGINES.each_with_index do |engine, index|
      prefix = "target#{index}_"
      target = BoardTransfer::Database.new(conn, prefix)
      people_table = engine.start_with?("smf") ? "members" : "users"
      target.query("CREATE TABLE {prefix}#{people_table} (id INT PRIMARY KEY) ENGINE=InnoDB")
      staff_tables(target) if engine == "mybb18"
      cipher = BoardMove::HistoryCipher.load!(key)
      BoardMove::NativeHistoryStore.new(target, engine, cipher).prepare!
      target = BoardTransfer::Database.new(conn, prefix)
      build = -> { BoardMove::NativeHistoryStore.new(target, engine, cipher) }
      target.snapshot(write: true) do
        store = build.call.read(writing: true)
        rows.each { |row| store.append(row) }
        store.finish
      end
      check(build.call.read.count.zero?, "Staff rehearsal committed history")
      target.snapshot(write: true, commit: true) do
        store = build.call.read(writing: true)
        rows.each { |row| store.append(row) }
        store.finish
      end
      encrypted = target.query("SELECT entry FROM {prefix}rubyboard_history ORDER BY seq").rows.inspect
      check(!encrypted.include?(MARK) && !encrypted.include?(SAFE_ARGS), "Staff records not sealed at rest")
      fresh_tables, returned, _, copied = capture(target, engine, root, flag: "no", key: key)
      check(fresh_tables.empty? && returned == rows && BoardMove::HistoryComparison.compare(original, copied)[:ok], "Protected return differed on #{engine}")
      if engine == "mybb18"
        check(before.keys.all? { |table| target.query("SELECT COUNT(*) FROM {prefix}#{table}").rows == [[0]] }, "Live staff rows were created")
      end
      puts "#{engine} passed rollback and exact protected return of #{returned.size} staff records"
    end
    bad = BoardTransfer::Database.new(conn, "bad_")
    bad.query("CREATE TABLE {prefix}adminlog (uid INT) ENGINE=InnoDB")
    bad.insert("adminlog", uid: 42)
    rejects(/Incomplete adminlog/) { capture(bad, "mybb18", root, flag: "yes", key: key) }
    wide = BoardTransfer::Database.new(conn, "wide_")
    staff_tables(wide)
    wide.query("ALTER TABLE {prefix}adminlog MODIFY data LONGTEXT NOT NULL")
    wide.insert("adminlog", base)
    rejects(/Unsupported adminlog staff history column types or widths/) { capture(wide, "mybb18", root, flag: "yes", key: key) }
    after = before.keys.to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.first.first] }
    check(before == after, "Source rows changed")
    puts "Staff capture preserved #{rows.size} rows, including 65 duplicate actions and six masked-field notices. Source unchanged."
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
