#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes PREFIX=helptest<new>_ MYBB_ROOT=/local/mybb PHP_BIN=php ruby test/ops/native_help.rb
require "trilogy"
require "json"
require "open3"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_help"

abort "Choose a disposable prefix and local socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ENV.fetch("PREFIX").match?(/\Ahelptest[a-z0-9]{1,14}_\z/) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
base = ENV.fetch("PREFIX")

class HelpPackage
  attr_reader :rows, :history_key
  def initialize(rows = [], key:)
    @rows, @history_key = rows, key
  end
  def each(&block) = @rows.each(&block)
  def add(kind, **row) = @rows << row.merge("type" => kind)
  def add_history(*) = raise("Unexpected staff history in fixture")
end

def assert(condition, message)
  raise message unless condition
end

def reject
  yield
  raise "Expected rejected help data"
rescue BoardMove::Invalid
end

fixture_php = File.expand_path("mybb_help_fixture.php", __dir__)
stock_sql, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), fixture_php, ENV.fetch("MYBB_ROOT"))
assert(status.success?, "Stock MyBB fixture failed: #{err}")
stock_queries = JSON.parse(stock_sql)
assert(stock_queries.size == 11, "Expected two stock sections and seven documents")
cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
issues = []
issue = ->(*row) { issues << row }
created = []
make_db = lambda do |suffix, engine, help_tables: false|
  prefix = base + suffix + "_"
  db = BoardTransfer::Database.new(connection, prefix)
  assert(db.table_names.empty?, "Prefix already used")
  created << prefix
  actor = engine.start_with?("smf") ? "members" : "users"
  db.query("CREATE TABLE {prefix}#{actor} (id INT PRIMARY KEY) ENGINE=InnoDB")
  if help_tables
    stock_queries.each { |sql| db.query(sql.sub(/\bmybb_help/, "{prefix}help")) }
  end
  db = BoardTransfer::Database.new(connection, prefix)
  BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
  BoardTransfer::Database.new(connection, prefix)
end
read = lambda do |db, engine, preserve|
  ENV["PRESERVE_HELP"] = preserve ? "yes" : "no"
  package = HelpPackage.new(key: cipher)
  db.snapshot do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.export(members: Set.new, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
    BoardMove::NativeHelp.new(db, engine, issue: issue).export(package, history: history)
  end
  package.rows
end
write = lambda do |db, engine, rows, commit|
  package = HelpPackage.new(rows, key: cipher)
  db.snapshot(write: true, commit: commit) do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    BoardMove::NativeHelp.new(db, engine, issue: issue).apply(package, history: history)
    history.finish
  end
end
native = ->(db) { [db.query("SELECT * FROM {prefix}helpsections ORDER BY sid").rows, db.query("SELECT * FROM {prefix}helpdocs ORDER BY hid").rows] }

begin
  source = make_db.call("source", "mybb18", help_tables: true)
  originals = read.call(source, "mybb18", true)
  assert(originals.size == 9 && originals.all? { |r| r["language_pack"] }, "Stock help/language flags lost")
  assert(read.call(source, "mybb18", false).empty?, "Unrequested raw MyBB help export")
  source.insert("helpsections", sid: 50, name: "", description: "", enabled: 0, usetranslation: -1, disporder: 65_535)
  source.insert("helpdocs", hid: 51, sid: 42, name: "Private fictional 😀", description: "\0\n" * 32_767 + "x",
    document: "<b>literal</b> [MyCode] & \"\r\n".ljust(65_535, "x"), enabled: 0, usetranslation: 0, disporder: 0)
  source.insert("helpdocs", hid: 52, sid: 0, name: "", description: "", document: "", enabled: -1, usetranslation: 0, disporder: 1)
  source_snapshot = native.call(source)
  rows = read.call(source, "mybb18", true)
  assert(rows.size == 12 && rows.map { |r| r["catalog"] }.uniq.one?, "Missing custom/blank/orphan help")
  assert(read.call(source, "mybb18", true) == rows && native.call(source) == source_snapshot, "Capture unstable or changed source")
  orphan = rows.find { |r| r["id"] == 51 }
  assert(orphan["fields"]["sid"] == 42 && orphan["fields"]["description"].bytesize == 65_535 && orphan["fields"]["document"].bytesize == 65_535, "Large orphan changed")
  fields = BoardMove::ProtectedHelp.build(orphan, engine: "mybb18", origin: "a" * 32, index: 1)
  assert(BoardMove::ProtectedHelp.read(fields) == orphan, "Codec lost fields")
  reject { BoardMove::ProtectedHelp.read(fields.merge("expires" => 99)) }
  reject { BoardMove::ProtectedHelp.read(fields.merge("data" => { "record" => "{}" })) }

  BoardMove::ENGINES.each_with_index do |engine, index|
    dest = make_db.call("d#{index}", engine, help_tables: engine == "mybb18")
    untouched = native.call(dest) if engine == "mybb18"
    write.call(dest, engine, rows, false)
    assert(read.call(dest, engine, false).empty?, "Trial wrote help")
    write.call(dest, engine, rows, true)
    recovered = read.call(dest, engine, false)
    assert(recovered == rows, "Protected return lost help")
    write.call(dest, engine, rows, true)
    assert(read.call(dest, engine, false) == rows, "Catalog multiplied")
    reject { write.call(dest, engine, rows + [rows.first], true) }
    changed = rows.map(&:dup)
    changed[0] = changed[0].merge("fields" => changed[0]["fields"].merge("name" => "Different"))
    reject { write.call(dest, engine, changed, true) }
    assert(read.call(dest, engine, false) == rows, "Rejected write changed archive")
    raw = dest.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.join
    assert(!raw.include?("Private fictional") && !raw.include?("[MyCode]"), "Plaintext in protected archive")
    if engine == "mybb18"
      assert(native.call(dest) == untouched, "Native help was modified")
      both = read.call(dest, engine, true)
      assert(both.size == rows.size + originals.size && both.map { |r| r["catalog"] }.uniq.size == 2, "Current distinct MyBB catalog lost")
      write.call(dest, engine, both, true)
      assert(read.call(dest, engine, true).size == both.size, "Unchanged current MyBB catalog multiplied")
      dest.update("helpdocs", "hid", 1, document: "Local change")
      altered = read.call(dest, engine, true)
      assert(altered.size == both.size + originals.size && altered.map { |r| r["catalog"] }.uniq.size == 3, "Changed local catalog lost")
    end
    puts "#{engine}: rollback, exact private return, duplicate catalog and conflict checks passed"
  end
  source.query("DROP TABLE {prefix}helpsections")
  source = BoardTransfer::Database.new(connection, base + "source_")
  reject { read.call(source, "mybb18", true) }
  assert(issues.any? { |r| r.last.include?("language-pack") }, "Language pack review missing")
ensure
  created.each do |prefix|
    db = BoardTransfer::Database.new(connection, prefix)
    db.table_names.each { |table| db.query("DROP TABLE {prefix}#{table}") }
  end
  connection.close
end
puts "All seven help archive profiles and stock installer fixture passed."
