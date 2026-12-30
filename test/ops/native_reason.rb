#!/usr/bin/env ruby
# Use existing stock synthetic reason table definitions/seeds on an offline
# lab socket. All fixture modifications and DDL belong to a new scratch prefix.
require "json"
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_reason"
require_relative "reason_fixture"

abort "Choose a disposable prefix and local socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ENV.fetch("PREFIX").match?(/\Areasontest[a-z0-9]{1,14}_\z/) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
templates = %w[PHPBB MYBB].to_h do |name|
  db, prefix = ENV.fetch("#{name}_DB"), ENV.fetch("#{name}_PREFIX")
  abort "Unsafe stock template identifier" unless db.match?(/\A[a-z0-9_]{1,60}\z/) && prefix.match?(/\A[a-z0-9_]{1,30}_\z/)
  [name, [db, prefix]]
end
base = ENV.fetch("PREFIX")

class ReasonPackage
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
  raise "Expected rejected reporting reason operation"
rescue BoardMove::Invalid
end

fixture = ReasonFixture.rows
fixture.each { |row| BoardMove::ReasonRecord.validate!(row) }
fixture.group_by { |row| row["catalog"] }.each_value do |rows|
  seq = BoardMove::ReasonRecord::Sequence.new
  rows.reverse_each { |row| seq.accept(row) }
  check(seq.finish!, "Reverse multipart order refused")
  reject { seq.accept(rows.first) }
end
parts = fixture.select { |row| row["catalog"] == "d" * 32 }
parent, first, final = parts
verify = ->(rows) { seq = BoardMove::ReasonRecord::Sequence.new; rows.each { |row| seq.accept(row) }; seq.finish! }
reject { verify.call([parent, first]) }
reject { verify.call([first, final]) }
reject { verify.call([parent, first, first, final]) }
reject { verify.call([parent, first.merge("fields" => first["fields"].merge("text" => "too short")), final]) }
reject { verify.call([parent.merge("fields" => parent["fields"].merge("description_bytes" => parent["fields"]["description_bytes"] + 1)), first, final]) }
reject { verify.call([parent.merge("fields" => parent["fields"].except("description_parts", "description_bytes")), first]) }
reject { BoardMove::ReasonRecord.validate!(first.merge("id" => first["id"] + 1)) }
reject { BoardMove::ReasonRecord.validate!(fixture.last.merge("id" => 0)) }

cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
issues = []
issue = ->(*row) { issues << row }
created = []
make_db = lambda do |suffix, engine, seeded: true|
  prefix = base + suffix + "_"
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Prefix already used")
  created << prefix
  actor = engine.start_with?("smf") ? "members" : "users"
  db.query("CREATE TABLE {prefix}#{actor} (id INT PRIMARY KEY) ENGINE=InnoDB")
  if !engine.start_with?("smf")
    family = engine == "mybb18" ? "MYBB" : "PHPBB"
    schema, native_prefix = templates.fetch(family)
    table = engine == "mybb18" ? "reportreasons" : "reports_reasons"
    db.query("CREATE TABLE {prefix}#{table} LIKE `#{schema}`.`#{native_prefix}#{table}`")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM `#{schema}`.`#{native_prefix}#{table}`") if seeded
  end
  db = BoardTransfer::Database.new(connection, prefix)
  BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
  BoardTransfer::Database.new(connection, prefix)
end
read = lambda do |db, engine, preserve|
  ENV["PRESERVE_REASONS"] = preserve ? "yes" : "no"
  package = ReasonPackage.new(key: cipher)
  db.snapshot do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.export(members: Set.new, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
    BoardMove::NativeReason.new(db, engine, issue: issue).export(package, history: history)
  end
  package.rows
end
write = lambda do |db, engine, rows, commit|
  package = ReasonPackage.new(rows, key: cipher)
  db.snapshot(write: true, commit: commit) do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    reason = BoardMove::NativeReason.new(db, engine, issue: issue)
    reason.apply(package, history: history)
    history.finish
    reason.approval_input
  end
end

begin
  BoardMove::ENGINES.each_with_index do |engine, index|
    db = make_db.call("d#{index}", engine)
    supported = !engine.start_with?("smf")
    mybb = engine == "mybb18"
    table, key = mybb ? %w[reportreasons rid] : %w[reports_reasons reason_id]
    native = -> { supported ? db.query("SELECT * FROM {prefix}#{table} ORDER BY #{key}").rows : [] }
    if supported
      before = native.call
      stock = read.call(db, engine, true)
      check(stock.size == (mybb ? 5 : 4), "Unexpected stock report reasons")
      check(read.call(db, engine, false).empty? && native.call == before, "Default capture changed native data")
      db.query("SET SESSION sql_mode=CONCAT(@@sql_mode, ',NO_AUTO_VALUE_ON_ZERO')")
      if mybb
        db.insert(table, rid: 0, title: "", appliesto: "", extra: -1, disporder: 0)
        db.insert(table, rid: 4_294_967_295, title: "Literal <lang:unknown> 😀", appliesto: "unknown,post", extra: 1, disporder: 65_535)
      else
        db.insert(table, reason_id: 0, reason_title: "", reason_description: "", reason_order: 0)
        db.query("INSERT INTO {prefix}reports_reasons(reason_id,reason_title,reason_description,reason_order) VALUES (65535,'Synthetic long',CONCAT(REPEAT('x',131071),CONVERT(X'C3A9' USING utf8mb4),' & tail'),65535)")
      end
      raw = read.call(db, engine, true)
      check(raw.count { |r| r["kind"] == "reason" } == stock.size + 2 && raw.any? { |r| r["kind"] == "reason" && r["id"] == 0 }, "Zero/large native reason ID lost")
      if mybb
        check(raw.any? { |r| r["id"] == 4_294_967_295 && r.dig("fields", "title") == "Literal <lang:unknown> 😀" }, "MyBB literal reason changed")
      else
        long = raw.find { |r| r["kind"] == "reason" && r["id"] == 65_535 }
        chunks = raw.select { |r| r["kind"] == "description" }.sort_by { |r| r["id"] }
        check(chunks.size == 2 && chunks.first.dig("fields", "text").bytesize == 131_071 && long.dig("fields", "description_parts") == 2, "UTF-8 boundary splitting failed")
        check(chunks.map { |r| r.dig("fields", "text") }.join == "x" * 131_071 + "é & tail", "Long report reason changed")
      end
      check(read.call(db, engine, true) == raw, "Captured reason catalog is unstable")
    end
    untouched = native.call
    write.call(db, engine, fixture.reverse, false)
    check(read.call(db, engine, false).empty? && native.call == untouched, "Rehearsal left reasons")
    write.call(db, engine, fixture.reverse, true)
    ReasonFixture.check!(read.call(db, engine, false))
    check(native.call == untouched, "Native report reasons were changed")
    write.call(db, engine, fixture, true)
    ReasonFixture.check!(read.call(db, engine, false))
    reject { write.call(db, engine, fixture.reject { |r| r == final }, true) }
    changed = fixture.map(&:dup)
    changed[0] = changed[0].merge("fields" => changed[0]["fields"].merge("reason_title" => "different"))
    reject { write.call(db, engine, changed, true) }
    ReasonFixture.check!(read.call(db, engine, false))
    check(native.call == untouched, "Rejected reason package changed native data")
    raw_history = db.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.join
    check(!raw_history.include?("<lang:report_reason_other>") && !raw_history.include?("Long explanation"), "Plaintext in protected reason table")
    if supported
      both = read.call(db, engine, true)
      check(both.size == fixture.size + raw.size, "Distinct current reason catalog lost")
      write.call(db, engine, both, true)
      check(read.call(db, engine, true).size == both.size, "Identical current catalog multiplied")
      db.query("ALTER TABLE {prefix}#{table} ADD COLUMN unexpected INT NOT NULL DEFAULT 0")
      reject { read.call(db, engine, true) }
    end
    puts "#{engine}: exact protected reasons (#{fixture.size}), rollback/replay#{supported ? ', stock and custom capture including zero' : ''} passed"
  end
  # Exercise the actual full MEDIUMTEXT storage bound once with a 3-byte
  # character crossing the nominal 128 KiB boundary. Digest and byte count
  # verify every byte without joining the maximal payload in memory.
  source = make_db.call("maxsrc", "phpbb33", seeded: false)
  max = BoardMove::ReasonRecord::MAX_DESCRIPTION
  source.query("INSERT INTO {prefix}reports_reasons (reason_id,reason_title,reason_description,reason_order) VALUES (1,'Maximum',CONCAT(REPEAT('x',131070),CONVERT(X'E6BCA2' USING utf8mb4),REPEAT('z',#{max - 131_073})),1)")
  expected_size, expected_hash = source.query("SELECT OCTET_LENGTH(reason_description),SHA2(reason_description,256) FROM {prefix}reports_reasons").rows.fetch(0)
  check(expected_size == max, "Synthetic maximum-sized source not installed")
  maximal = read.call(source, "phpbb33", true)
  def description_digest(rows)
    digest = Digest::SHA256.new
    count = 0
    rows.select { |r| r["kind"] == "description" }.sort_by { |r| r["id"] }.each do |r|
      value = r.dig("fields", "text")
      digest.update(value)
      count += value.bytesize
    end
    [count, digest.hexdigest]
  end
  remaining = maximal.find { |r| r["kind"] == "reason" }
  check(remaining.dig("fields", "description_parts") == BoardMove::ReasonRecord::MAX_PARTS && description_digest(maximal) == [max, expected_hash], "Full MEDIUMTEXT description lost bytes")
  target = make_db.call("maxdst", "smf21")
  write.call(target, "smf21", maximal.reverse, true)
  returned = read.call(target, "smf21", false)
  check(returned.size == maximal.size && description_digest(returned) == [max, expected_hash], "Full protected description changed")
  puts "Full #{max}-byte stock phpBB MEDIUMTEXT preserved in #{maximal.size - 1} UTF-8 parts and returned through encrypted SMF archive."
ensure
  created.each do |prefix|
    db = BoardTransfer::Database.new(connection, prefix)
    db.table_names.each { |table| db.query("DROP TABLE {prefix}#{table}") }
  end
  connection.close
end
