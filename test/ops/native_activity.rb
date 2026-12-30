#!/usr/bin/env ruby
# Use a private socket-only synthetic database, a new prefix and the stock
# fixture database/prefix for each family. Existing templates are schema-only reads.
require "json"
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_activity"
require_relative "activity_fixture"

abort "Choose a disposable prefix and local socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ENV.fetch("PREFIX").match?(/\Aacttest[a-z0-9]{1,14}_\z/) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
templates = %w[smf20 smf21 mybb18].to_h do |engine|
  name = engine.upcase
  db, prefix = ENV.fetch("#{name}_DB"), ENV.fetch("#{name}_PREFIX")
  abort "Unsafe stock template identifier" unless db.match?(/\A[a-z0-9_]{1,60}\z/) && prefix.match?(/\A[a-z0-9_]{1,30}_\z/)
  [engine, [db, prefix]]
end
base = ENV.fetch("PREFIX")

class ActivityPackage
  attr_reader :rows, :history_key
  def initialize(rows = [], key:)
    @rows, @history_key = rows, key
  end
  def each(&block) = @rows.each(&block)
  def add(kind, **row) = @rows << row.merge("type" => kind)
  def add_history(*) = raise("Unexpected staff history in fixture")
end

def check(value, error)
  raise error unless value
end

def reject
  yield
  raise "Expected rejected activity operation"
rescue BoardMove::Invalid
end

fixture = ActivityFixture.rows
fixture.each { |row| BoardMove::ActivityRecord.validate!(row) }
fixture.group_by { |row| row["catalog"] }.each_value do |rows|
  seq = BoardMove::ActivityRecord::Sequence.new
  rows.reverse_each { |row| seq.accept(row) }
  check(seq.finish!, "Reverse ordinal sequence refused")
  reject { seq.accept(rows.first) }
  reject do
    seq = BoardMove::ActivityRecord::Sequence.new
    seq.accept(rows.last)
    seq.finish!
  end
  reject do
    seq = BoardMove::ActivityRecord::Sequence.new
    seq.accept(rows.first)
    seq.accept(rows.first.merge("id" => 2))
  end
end
cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
issues = []
issue = ->(*row) { issues << row }
created = []
make_db = lambda do |suffix, engine|
  prefix = base + suffix + "_"
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Prefix already used")
  created << prefix
  actor = engine.start_with?("smf") ? "members" : "users"
  db.query("CREATE TABLE {prefix}#{actor} (id INT PRIMARY KEY) ENGINE=InnoDB")
  if templates.key?(engine)
    schema, native_prefix = templates.fetch(engine)
    table = engine == "mybb18" ? "stats" : "log_activity"
    db.query("CREATE TABLE {prefix}#{table} LIKE `#{schema}`.`#{native_prefix}#{table}`")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
  BoardTransfer::Database.new(connection, prefix)
end
read = lambda do |db, engine, preserve|
  ENV["PRESERVE_ACTIVITY"] = preserve ? "yes" : "no"
  package = ActivityPackage.new(key: cipher)
  db.snapshot do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.export(members: Set.new, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
    BoardMove::NativeActivity.new(db, engine, issue: issue).export(package, history: history)
  end
  package.rows
end
write = lambda do |db, engine, rows, commit, restore: false, catalog: nil|
  ENV["RESTORE_ACTIVITY"] = restore ? "yes" : "no"
  ENV["ACTIVITY_CATALOG"] = catalog
  package = ActivityPackage.new(rows, key: cipher)
  db.snapshot(write: true, commit: commit) do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    activity = BoardMove::NativeActivity.new(db, engine, issue: issue)
    activity.apply(package, history: history)
    history.finish
    activity.approval_input
  end
end

begin
  BoardMove::ENGINES.each_with_index do |engine, index|
    db = make_db.call("d#{index}", engine)
    supported = templates.key?(engine)
    mybb = engine == "mybb18"
    table, key, counter = mybb ? %w[stats dateline numusers] : %w[log_activity date hits]
    query = if mybb
      "SELECT dateline,numusers,numthreads,numposts FROM {prefix}stats ORDER BY dateline"
    else
      "SELECT CAST(date AS CHAR),hits,topics,posts,registers,most_on FROM {prefix}log_activity ORDER BY date"
    end
    live = -> { supported ? db.query(query).rows : [] }
    if supported
      selected_engine = engine == "smf20" ? "smf21" : engine == "smf21" ? "smf20" : "mybb18"
      chosen = fixture.select { |row| row["engine"] == selected_engine }
      catalog = chosen.first.fetch("catalog")
      original_conflict = chosen[1].fetch("fields").merge(counter => 999)
      db.insert(table, original_conflict)
      db.insert(table, chosen[2].fetch("fields"))
      db.insert(table, chosen[0].fetch("fields"))
      recent_key = mybb ? Time.now.utc.to_i : Time.now.utc.to_date.iso8601
      current = chosen[4].fetch("fields").merge(key => recent_key)
      db.insert(table, current)
      start = live.call
      captured = read.call(db, engine, true)
      check(captured.size == 4 && captured.map { |r| r["id"] } == [1,2,3,4], "Zero/current/native activity capture failed")
      check(captured.map { |r| r["fields"].values }.map(&:size).uniq.one?, "Activity shape changed")
      check(captured == read.call(db, engine, true) && live.call == start, "Raw capture changed native data")
      check(read.call(db, engine, false).empty?, "Unrequested raw activity capture")
    end
    baseline = live.call
    # Protected samples are independent of their destination engine and can
    # arrive in reverse ordinal order without changing their identities.
    write.call(db, engine, fixture.reverse, false)
    check(read.call(db, engine, false).empty? && baseline == live.call, "Trial wrote activity")
    write.call(db, engine, fixture.reverse, true)
    ActivityFixture.check!(read.call(db, engine, false))
    check(baseline == live.call, "Default migration installed active history")
    write.call(db, engine, fixture, true)
    ActivityFixture.check!(read.call(db, engine, false))
    if supported
      reject { write.call(db, engine, fixture, true, restore: true) }
      reject { write.call(db, engine, fixture, true, restore: true, catalog: "d" * 32) }
      bad = mybb ? "a" * 32 : "c" * 32
      reject { write.call(db, engine, fixture, true, restore: true, catalog: bad) }
      check(baseline == live.call, "Rejected restoration changed activity")
      trial = write.call(db, engine, fixture.reverse, false, restore: true, catalog: catalog)
      check(live.call == baseline, "Restoration trial wrote active history")
      conflict_key = chosen[1].fetch("fields").fetch(key)
      # Update only our scratch row. Date keys are validated literals; the
      # normal bridge never updates existing activity.
      db.query("UPDATE {prefix}#{table} SET #{counter}=998 WHERE #{key}=#{mybb ? conflict_key : "'#{conflict_key}'"}")
      changed = live.call
      refreshed = write.call(db, engine, fixture.reverse, false, restore: true, catalog: catalog)
      check(trial != refreshed && changed == live.call, "Stale activity approval failed to change")
      committed = write.call(db, engine, fixture.reverse, true, restore: true, catalog: catalog)
      check(committed == refreshed, "Restoration approval changed without intervening data")
      live_fields = live.call
      inserted = chosen[3].fetch("fields").values
      check(live_fields.size == changed.size + 1 && live_fields.include?(inserted) && (changed - live_fields).empty?, "Old activity restoration or conflict preservation failed")
      check(issues.any? { |row| row.last.include?("conflicting native activity") } && issues.any? { |row| row.last.include?("recent or future") } &&
        issues.any? { |row| row.last.include?("ambiguous native dates") }, "Restoration skip reasons missing")
      ActivityFixture.check!(read.call(db, engine, false))
      combined = read.call(db, engine, true)
      check(combined.size == fixture.size + live_fields.size, "Native snapshot change was lost")
    else
      reject { write.call(db, engine, fixture, true, restore: true, catalog: "a" * 32) }
    end
    puts "#{engine}: protected exact return, rollback, replay#{supported ? ', native restore conflict, cutoff and stale decisions' : ''} passed"
  end
  source = make_db.call("batch", "smf21")
  251.times do |i|
    source.insert("log_activity", date: (Date.new(2000,1,1) + i).iso8601, hits: i,
      topics: 0, posts: 0, registers: 0, most_on: 0)
  end
  rows = read.call(source, "smf21", true)
  check(rows.size == 251 && rows.last["id"] == 251 && rows.last.dig("fields", "hits") == 250, "Bounded date pages lost rows")
  source.query("ALTER TABLE {prefix}log_activity ADD COLUMN unrecognized INT NOT NULL DEFAULT 0")
  reject { read.call(source, "smf21", true) }
  puts "Bounded paging, exact source schema and malformed sequences passed."
ensure
  created.each do |prefix|
    db = BoardTransfer::Database.new(connection, prefix)
    db.table_names.each { |table| db.query("DROP TABLE {prefix}#{table}") }
  end
  connection.close
end
