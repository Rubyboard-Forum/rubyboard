#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes MYBB_ROOT=/local/mybb PHP_BIN=php ruby test/ops/restore_help.rb
# Uses only DB_SOCKET, DB_USER and optional DB_PASSWORD_FILE. Creates and drops
# its own random rb_help39_* database on a local socket-only MariaDB lab.
require "trilogy"
require "json"
require "open3"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_help"

class RestoreHelpPackage
  attr_reader :rows, :history_key
  def initialize(rows, key)
    @rows, @history_key = rows, key
  end
  def each(&block) = @rows.each(&block)
  def add(kind, **row) = @rows << row.merge("type" => kind)
  def add_history(*) = raise("Unexpected staff history")
end

def check(condition, message)
  raise message unless condition
end

def reject
  yield
  raise "Expected MyBB help restoration refusal"
rescue BoardMove::Invalid
end

CATALOG = "a1" * 16
def entry(id, sid: nil, **changes)
  fields = { "name" => "Práctica #{id}", "description" => "Film & paper", "enabled" => 1,
    "usetranslation" => 0, "disporder" => 7 }
  fields.merge!("sid" => sid, "document" => "Work slowly.\r\nA camera 🎞") if sid
  fields.merge!(changes.transform_keys(&:to_s))
  { "type" => "help_record", "engine" => "mybb18", "catalog" => CATALOG, "kind" => sid ? "document" : "section",
    "id" => id, "fields" => fields, "language_pack" => fields["usetranslation"] != 0 }
end

abort "A disposable socket-only lab is required" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
fixture = File.expand_path("mybb_help_fixture.php", __dir__)
stock, errors, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), fixture, ENV.fetch("MYBB_ROOT"))
check(status.success?, "Cannot load stock MyBB help fixtures: #{errors}")
queries = JSON.parse(stock)
check(queries.length == 11, "Expected stock section and document tables with nine entries")
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
check(connection.query("SELECT @@skip_networking").rows == [[1]], "Socket-only lab required")
schema = "rb_help39_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  db = BoardTransfer::Database.new(connection, "mybb_")
  queries.each { |sql| db.query(sql) }
  db.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY) ENGINE=InnoDB")
  cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
  BoardMove::NativeHistoryStore.new(db, "mybb18", cipher).prepare!
  db = BoardTransfer::Database.new(connection, "mybb_")
  issues = []
  issue = ->(*row) { issues << row }
  read = lambda do |preserve|
    ENV["PRESERVE_HELP"] = preserve ? "yes" : "no"
    package = RestoreHelpPackage.new([], cipher)
    db.snapshot do
      history = BoardMove::NativeHistory.new(db, "mybb18", package)
      history.export(members: Set.new, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
      BoardMove::NativeHelp.new(db, "mybb18", issue: issue).export(package, history: history)
    end
    package.rows
  end
  write = lambda do |rows, catalog: CATALOG, commit: false, restore: true, approval: nil|
    ENV["RESTORE_HELP"] = restore ? "yes" : "no"
    ENV["HELP_CATALOG"] = catalog
    package = RestoreHelpPackage.new(rows, cipher)
    db.snapshot(write: true, commit: commit) do
      history = BoardMove::NativeHistory.new(db, "mybb18", package)
      history.prepare
      help = BoardMove::NativeHelp.new(db, "mybb18", issue: issue)
      help.apply(package, history: history)
      history.finish
      raise BoardMove::Invalid, "Stale help approval" if approval && approval != help.approval_input
      [help.approval_input, help.restoration]
    end
  end
  state = -> { %w[helpsections helpdocs].map { |table| db.query("SELECT * FROM {prefix}#{table} ORDER BY 1").rows } }
  stock_rows = read.call(true).map { |row| row.merge("catalog" => CATALOG) }
  check(stock_rows.size == 9, "Stock help not captured")
  db.insert("helpsections", entry(41, name: "Existing")["fields"].merge("sid" => 41))
  db.insert("helpdocs", entry(100, sid: 42, name: "Orphan")["fields"].merge("hid" => 100))
  db.insert("helpdocs", entry(101, sid: 99, name: "Taken")["fields"].merge("hid" => 101))
  db.insert("helpsections", entry(44)["fields"].merge("sid" => 44))
  db.insert("helpdocs", entry(102, sid: 44)["fields"].merge("hid" => 102))
  before = state.call
  safe = [entry(30), entry(30, sid: 30), entry(31, sid: 30, enabled: 0, document: "x" * 65_535)]
  safe.concat((200..224).map { |id| entry(id, sid: 30) })
  unsupported = [entry(11, name: "<em>Name</em>"), entry(12, sid: 11), entry(13, sid: 500),
    entry(14, sid: 30, description: "<i>Other</i>"), entry(15, sid: 30, document: "[img]a[/img]"),
    entry(16, sid: 30, document: "&#60;"), entry(17, sid: 30, document: "{1}"),
    entry(18, sid: 30, document: "\x00"), entry(19, sid: 30, usetranslation: 1), entry(20, enabled: -1),
    entry(21, sid: 30, name: ""), entry(22, usetranslation: 1), entry(65_535), entry(65_535, sid: 30)]
  conflicts = [entry(41), entry(45, sid: 41), entry(42), entry(46, sid: 42), entry(43),
    entry(101, sid: 43), entry(47, sid: 43), entry(48, sid: 44)]
  other = entry(70).merge("catalog" => "b2" * 16)
  rows = (stock_rows + safe + unsupported + conflicts + [entry(44), other]).reverse
  reject { write.call(rows, catalog: nil) }
  reject { write.call(rows, catalog: "bad") }
  reject { write.call(rows, catalog: "0" * 32) }
  reject { write.call(rows + [rows.first]) }
  reject { BoardMove::NativeHelp.new(db, "smf21", issue: issue).apply(rows, history: nil) }
  check(write.call(rows, restore: false).last.nil?, "Default restoration was enabled")
  approval, counts = write.call(rows)
  expected = { catalog: CATALOG, inserted: safe.size, matched: 10, skipped: unsupported.size, conflicts: conflicts.size }
  check(counts == expected, "Wrong restoration plan #{counts.inspect}")
  check(issues.any? { |row| row.last.include?("65535") }, "Missing ID exhaustion warning")
  check(write.call(rows).first == approval, "Unstable restoration rehearsal")
  check(write.call(rows, catalog: other["catalog"]).first != approval, "Approval not scoped to catalog")
  check(state.call == before && read.call(false).empty?, "Rehearsal left changes")
  db.update("helpsections", "sid", 41, name: "Different conflict")
  reject { write.call(rows, commit: true, approval: approval) }
  check(read.call(false).empty?, "Stale approval committed protected history")
  db.update("helpsections", "sid", 41, name: "Existing")
  check(state.call == before, "Stale approval committed native changes")
  check(write.call(rows, commit: true, approval: approval).last == expected, "Commit plan changed")
  saved = state.call
  saved.zip(before).each { |after, prior| check((prior - after).empty?, "Existing help overwritten") }
  check(saved.zip(before).sum { |after, prior| after.size - prior.size } == safe.size, "Unexpected installed help")
  safe.each do |row|
    table, key = row["kind"] == "section" ? %w[helpsections sid] : %w[helpdocs hid]
    fields = row["fields"].merge("enabled" => 0)
    actual = db.query("SELECT #{fields.keys.join(',')} FROM {prefix}#{table} WHERE #{key}=#{row['id']}").rows
    check(actual == [fields.values], "Installed help is enabled or changed")
  end
  # Stock misc.php checks both flags on direct document links as well as
  # help search results. The ACP may show the disabled titles immediately.
  flags = db.query("SELECT h.enabled,s.enabled FROM {prefix}helpdocs h LEFT JOIN {prefix}helpsections s ON s.sid=h.sid WHERE h.hid=30").rows
  check(flags == [[0, 0]], "Direct help page available")
  check(read.call(false) == rows, "Protected original help changed")
  check(write.call(rows, commit: true).last == expected.merge(inserted: 0, matched: safe.size + 10), "Repeated import duplicated help")
  check(state.call == saved && read.call(false) == rows, "Repeated import changed help")
  check(!issues.to_s.include?("Práctica") && !approval.to_s.include?("Práctica"), "Help text entered diagnostics")
  db.query("DELETE FROM {prefix}helpdocs WHERE sid=1")
  db.query("DELETE FROM {prefix}helpsections WHERE sid=1")
  reserve = [entry(1), entry(3, sid: 60), entry(60)].map { |row| row.merge("catalog" => "c3" * 16) }
  result = write.call(reserve, catalog: "c3" * 16).last
  check(result[:inserted] == 1 && result[:skipped] == 2, "Reused a stock shortcut")
  db.query("CREATE TRIGGER mybb_help_test BEFORE INSERT ON {prefix}helpdocs FOR EACH ROW SET NEW.enabled=1")
  reject { write.call(reserve, catalog: "c3" * 16) }
  db.query("DROP TRIGGER mybb_help_test")
  db.query("ALTER TABLE {prefix}helpdocs MODIFY COLUMN name varchar(121) NOT NULL")
  reject { write.call(rows) }
  db.query("ALTER TABLE {prefix}helpdocs MODIFY COLUMN name varchar(120) NOT NULL, ENGINE=MyISAM")
  reject { write.call(rows) }
  puts "MyBB help restore passed with stock installer schema, encrypted return, #{safe.size} disabled inserts, conflicts, skips, stale approval and rollback."
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
