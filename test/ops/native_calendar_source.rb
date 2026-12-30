#!/usr/bin/env ruby
# Use only a local disposable stock native fixture as the source, and a fresh
# scratch prefix as the target. Existing source tables are queried, never changed.
require "json"
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_calendar_source"
require_relative "calendar_fixture"

engine = ARGV.fetch(0)
abort "Use a supported disposable native calendar profile" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::CalendarRecord::ENGINES.include?(engine)
source_db = ENV.fetch("TEMPLATE_DB")
source_prefix = ENV.fetch("TEMPLATE_PREFIX")
prefix = ENV.fetch("PREFIX")
abort "Use safe identifiers, a new QA prefix and a private socket" unless source_db.match?(/\A[a-z0-9_]{1,60}\z/) &&
  source_prefix.match?(/\A[a-z0-9_]{1,30}_\z/) && prefix.match?(/\Acaltest[a-z0-9]{1,20}_\z/) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Scratch prefix already used" unless db.table_names.empty?

def check(value, error)
  raise error unless value
end

def reject
  yield
  raise "Expected rejected calendar record or schema"
rescue BoardMove::Invalid
end

def find(rows, kind, id)
  rows.find { |row| row["kind"] == kind && row["id"] == id } || raise("Missing #{kind} #{id}")
end

CalendarFixture.rows.each { |row| check(BoardMove::CalendarRecord.validate!(row) == row, "Invalid shared fixture") }
fields = BoardMove::CalendarRecord
issues = []
read = -> { db.snapshot { BoardMove::NativeCalendarSource.new(db, engine, issue: ->(*row) { issues << row }).each.to_a } }
tables = if engine == "mybb18"
  { "calendars" => nil, "events" => nil, "calendarpermissions" => nil, "usergroups" => nil,
    "settings" => "BINARY name='enablecalendar'" }
else
  { "calendar_holidays" => nil, "calendar" => nil,
    "permissions" => "BINARY permission IN (#{fields::SMF_PERMISSIONS.map { |name| "'#{name}'" }.join(',')})",
    "settings" => "BINARY variable IN (#{fields::SMF_SETTINGS.map { |name| "'#{name}'" }.join(',')})" }
end
created = []
begin
  tables.each do |table, condition|
    src = "`#{source_db}`.`#{source_prefix}#{table}`"
    db.query("CREATE TABLE {prefix}#{table} LIKE #{src}")
    created << table
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{src}#{" WHERE #{condition}" if condition}")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  stock = read.call
  counts = stock.group_by { |row| row["kind"] }.transform_values(&:size)
  if engine == "mybb18"
    check(counts["calendar"] == 1 && counts["event"].nil? && counts["policy"] == 7 && counts["setting"] == 1,
      "MyBB stock calendar, group policy or setting counts changed")
    calendar = find(stock, "calendar", 1).fetch("fields")
    db.insert("calendars", calendar.merge("cid" => 400, "name" => "Second calendar"))
    full = { "cid" => 400, "uid" => 999_999, "name" => "Private synthetic café", "description" => ("<x>\0\n" * 10_922).ljust(65_535, "x"),
      "visible" => -1, "private" => 1, "dateline" => 4_294_967_295, "starttime" => 1_800_000_000, "endtime" => 0,
      "timezone" => "-5.5", "ignoretimezone" => 1, "usingtime" => 0, "repeats" => ("a:1:{s:1:\"x\";s:1:\"y\";}" * 2000).ljust(65_535, "z") }
    db.insert("events", full.merge("eid" => 401))
    db.insert("events", full.merge("eid" => 402, "cid" => 999, "description" => "", "repeats" => "", "endtime" => 1, "private" => 0))
    denial = { "cid" => 400, "gid" => 1, "canviewcalendar" => 0, "canaddevents" => 0, "canbypasseventmod" => 0, "canmoderateevents" => 0 }
    2.times { db.insert("calendarpermissions", denial) }
    db.insert("calendarpermissions", denial.merge("canviewcalendar" => 1))
    103.times { |id| db.insert("calendarpermissions", denial.merge("cid" => 500 + id)) }
    later = read.call
    check(find(later, "event", 401)["fields"] == full, "Private large event or recurrence changed")
    check(later.count { |r| r["kind"] == "policy" && r["fields"] == denial } == 2, "Duplicate calendar policy lost")
    check(later.count { |r| r["kind"] == "policy" } == 7 + 106, "Paged policy rows lost")
    check(later.count { |r| r["kind"] == "calendar" } == 2, "Custom calendar lost")
    check(later.count { |r| r["kind"] == "event" } == 2, "Private or orphaned event lost")
    reject { fields.validate!(find(later, "event", 401).merge("fields" => full.merge("visibility" => 1))) }
    reject { fields.validate!(find(later, "event", 401).merge("fields" => full.merge("description" => "x" * 65_536))) }
    check(JSON.generate(find(later, "event", 401)).bytesize < 1_048_576, "Stock maximum event exceeds package row size")
  else
    expected = engine == "smf20" ? 115 : 203
    sentinel = engine == "smf20" ? "0004" : "1004"
    check(counts["holiday"] == expected && counts["event"].nil? && stock.count { |r| r["kind"] == "holiday" && r.dig("fields", "event_date").start_with?(sentinel) } == 14,
      "Stock SMF holiday count or sentinel changed")
    db.insert("calendar_holidays", id_holiday: 600, event_date: sentinel + "-02-29", title: "")
    db.insert("calendar_holidays", id_holiday: 601, event_date: "0000-00-00", title: "Old placeholder")
    event = { "start_date" => "2027-10-31", "end_date" => "2027-11-01", "id_board" => 3, "id_topic" => 0,
      "title" => "Literal <b>meeting</b> café", "id_member" => 900 }
    event.merge!("start_time" => "02:30:00", "end_time" => "03:00:00", "timezone" => "Europe/Madrid", "location" => "Club room") if engine == "smf21"
    db.insert("calendar", event.merge("id_event" => 602))
    if engine == "smf21"
      db.query("INSERT INTO {prefix}calendar (id_event,start_date,end_date,id_board,id_topic,title,id_member,start_time,end_time,timezone,location) VALUES (603,'2027-01-01','2027-01-01',0,0,'Nullable',0,NULL,'12:00:00',NULL,'')")
    end
    db.insert("permissions", id_group: -2, permission: "calendar_view", add_deny: 0)
    db.insert("permissions", id_group: 333, permission: "admin_forum", add_deny: 1)
    db.insert("settings", variable: "smtp_password", value: "synthetic exclusion marker")
    later = read.call
    check(find(later, "holiday", 600)["fields"] == { "event_date" => sentinel + "-02-29", "title" => "" }, "Leap sentinel changed")
    check(find(later, "holiday", 601).dig("fields", "event_date") == "0000-00-00", "Zero date changed")
    check(find(later, "event", 602)["fields"] == event, "SMF event fields changed")
    if engine == "smf21"
      fields_603 = find(later, "event", 603).fetch("fields")
      check(fields_603.values_at("start_time", "end_time", "timezone") == [nil, "12:00:00", nil], "SMF nullable time or zone changed")
    end
    check(later.any? { |r| r["kind"] == "policy" && r["fields"] == { "id_group" => -2, "permission" => "calendar_view", "add_deny" => 0 } }, "Calendar denial lost")
    check(later.none? { |r| r["fields"].values.include?("admin_forum") || r["fields"].values.include?("synthetic exclusion marker") }, "Unrelated security setting captured")
    reject { fields.validate!(find(later, "event", 602).merge("fields" => event.merge("id_topic" => -1))) }
    reject { fields.validate!(find(later, "holiday", 600).merge("id" => 65_536)) }
  end
  check(later == read.call, "Native calendar ordering or bytes changed on repeat")
  check(later.all? { |r| r["catalog"] == "0" * 32 }, "Adapter assigned catalog identity")
  check(issues.all? { |row| row[0] == "calendar_record" && row[2].is_a?(String) && !row[2].include?("Private synthetic") }, "Unsafe issue output")
  db.query("DROP TABLE {prefix}#{engine == 'mybb18' ? 'events' : 'calendar'}")
  db = BoardTransfer::Database.new(connection, prefix)
  reject { read.call }
  puts "#{engine}: stock #{counts.inspect}; exact custom rows, deterministic pagination, strict schema/fields and private evidence passed"
ensure
  db = BoardTransfer::Database.new(connection, prefix)
  created.each { |table| db.query("DROP TABLE IF EXISTS {prefix}#{table}") }
  connection.close
end
