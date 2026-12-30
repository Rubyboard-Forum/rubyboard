#!/usr/bin/env ruby
# Use a fresh rb_holiday39_* database on a local socket-only lab. Provide
# STOCK20/STOCK21 paths to converted SMF 2.0.19 and 2.1.8 stock SQL files.
# Only stock DDL and selected stock calendar settings are loaded. No native
# data is copied from an installed forum.
require "json"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_calendar"

abort "Choose a fresh synthetic holiday database" unless ENV["DISPOSABLE_TEST"] == "yes" && /\Arb_holiday39_[a-z0-9_]{1,30}\z/.match?(ENV.fetch("DB_NAME")) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
abort "Database must be empty" unless connection.query("SHOW TABLES").rows.empty?

class HolidayPackage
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

def reject(reason)
  yield
  raise "Expected rejected holiday restoration"
rescue BoardMove::Invalid => error
  raise unless reason.match?(error.message)
end

def record(engine, catalog, kind, id, fields)
  BoardMove::CalendarRecord.validate!({ "type" => "calendar_record", "engine" => engine, "catalog" => catalog, "kind" => kind, "id" => id, "fields" => fields })
end

def stock_fixture(db, source, prefix)
  %w[calendar_holidays calendar permissions settings].each do |table|
    ddl = source[/CREATE TABLE #{prefix}#{table}\s*\(.*?\) ENGINE=InnoDB DEFAULT CHARSET=utf8 COLLATE=utf8_general_ci;/m]
    raise "Missing exact SMF stock DDL" unless ddl
    db.query(ddl.sub(prefix, "{prefix}"))
  end
  %w[cal_enabled cal_showholidays cal_minyear cal_maxyear].each do |name|
    value = source[/\('#{name}', '([0-9]+)'\)/, 1]
    raise "Missing actual calendar stock seed" unless value
    db.insert("settings", variable: name, value: value)
  end
end

cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
issues = []
issue = ->(*row) { issues << row }
make_db = lambda do |engine, suffix|
  db = BoardTransfer::Database.new(connection, "hol#{suffix}_")
  check(db.table_names.empty?, "Scratch prefix already used")
  smf = engine.start_with?("smf")
  if smf
    source = File.read(ENV.fetch(engine == "smf20" ? "STOCK20" : "STOCK21"))
    prefix = engine == "smf20" ? "smfx2019_" : "smfx218_"
    stock_fixture(db, source, prefix)
  end
  db.query("CREATE TABLE {prefix}#{smf ? 'members' : 'users'} (id INT PRIMARY KEY) ENGINE=InnoDB")
  db = BoardTransfer::Database.new(connection, "hol#{suffix}_")
  BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
  BoardTransfer::Database.new(connection, "hol#{suffix}_")
end

read = lambda do |db, engine, capture: false|
  ENV["PRESERVE_CALENDAR"] = capture ? "yes" : "no"
  package = HolidayPackage.new(key: cipher)
  db.snapshot do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.export(members: Set.new, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
    BoardMove::NativeCalendar.new(db, engine, issue: issue).export(package, history: history)
  end
  package.rows
end

write = lambda do |db, engine, rows, commit:, restore: false, catalog: nil|
  ENV["RESTORE_HOLIDAYS"] = restore ? "yes" : "no"
  ENV["HOLIDAY_CATALOG"] = catalog
  package = HolidayPackage.new(rows, key: cipher)
  db.snapshot(write: true, commit: commit) do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    writer = BoardMove::NativeCalendar.new(db, engine, issue: issue)
    writer.apply(package, history: history)
    history.finish
    [writer.approval_input, writer.restoration]
  end
end

order = ->(rows) { rows.sort_by { |row| row.values_at("catalog", "kind", "id") } }
begin
  %w[smf20 smf21].each_with_index do |engine, index|
    source_engine = engine == "smf20" ? "smf21" : "smf20"
    native_year = engine == "smf20" ? "0004" : "1004"
    source_year = source_engine == "smf20" ? "0004" : "1004"
    catalog = "b" * 32
    other = "c" * 32
    source_holidays = [
      ["#{source_year}-02-29", "Leap club day"],
      ["#{source_year}-12-25", "Christmas"],
      ["2019-04-21", "Easter"],
      ["2020-04-12", "Easter"],
      ["2020-04-12", "Club anniversary"],
      ["2020-12-25", "Christmas"],
      ["#{source_year}-01-01", "new year's"],
      ["2027-02-29", "Invalid leap date"],
      ["2027-02-28", "<b>Markup</b>"],
      ["2027-03-01", "&lt;b&gt;Escaped markup&lt;/b&gt;"],
      ["2027-03-02", "[b]BBCode[/b]"],
      ["2030-07-14", 'Club &amp; café "Day"'],
      ["#{native_year}-01-03", "Fixed year collides with annual marker"],
      ["2030-07-14", 'Club &amp; café "Day"'],
      ["2030-08-03", "Annual Meeting"],
      ["2030-08-03", "annual meeting"],
      ["2030-10-10", "&" * 52],
      ["2030-10-11", "🚀"],
      ["2030-10-12", "Line\nbreak"],
      ["2030-10-13", "Copyright &copy;"],
      ["2027-01-01", "New Year's"],
      ["#{source_year}-05-01", "Founder's Day"],
      ["#{source_year}-06-01", "New festival"],
      ["2020-06-01", "New festival"],
      ["2010-02-28", ""],
      ["2004-02-29", "Past exact leap date"],
      ["2020-08-12", "Unsafe existing date conflict"]
    ]
    selected = source_holidays.map.with_index do |(date, title), n|
      record(source_engine, catalog, "holiday", n + 1, "event_date" => date, "title" => title)
    end
    event = { "start_date" => "2004-02-29", "end_date" => "2004-03-01", "id_board" => 99, "id_topic" => 100, "title" => "Private event", "id_member" => 33 }
    event.merge!("start_time" => nil, "end_time" => nil, "timezone" => nil, "location" => "Private place") if source_engine == "smf21"
    selected << record(source_engine, catalog, "event", 1, event)
    selected << record(source_engine, catalog, "setting", 1, "variable" => "cal_enabled", "value" => "1")
    selected << record(source_engine, catalog, "policy", 1, "id_group" => -1, "permission" => "calendar_view", "add_deny" => 1)
    rows = selected + [record(source_engine, other, "holiday", 1, "event_date" => "2031-02-01", "title" => "Unselected holiday")]
    incompatible = record("mybb18", "e" * 32, "setting", 1, "name" => "enablecalendar", "value" => "0")
    rows << incompatible
    db = make_db.call(engine, index.to_s)
    # Use stock equivalents plus synthetic conflicts. Existing holiday IDs
    # must stay fixed; no need to have source IDs available at the target.
    [["#{native_year}-12-25", "Christmas"], ["#{native_year}-01-01", "New Year's"],
      ["2020-05-01", "Founder's Day"], ["2020-08-12", "<b>Native unknown title</b>"]].each do |date, title|
      db.insert("calendar_holidays", event_date: date, title: title)
    end
    settings = -> { db.query("SELECT variable,value FROM {prefix}settings ORDER BY variable").rows }
    live = -> { db.query("SELECT id_holiday, CAST(event_date AS CHAR), title FROM {prefix}calendar_holidays ORDER BY id_holiday").rows }
    policy = -> { db.query("SELECT * FROM {prefix}permissions").rows }
    events = -> { db.query("SELECT * FROM {prefix}calendar").rows }
    initial = live.call
    initial_settings, initial_permissions, initial_events = settings.call, policy.call, events.call
    write.call(db, engine, rows, commit: false)
    check(read.call(db, engine).empty? && live.call == initial, "Default rollback retained rows")
    default = write.call(db, engine, rows, commit: true)
    check(default.last.nil? && live.call == initial && order.call(read.call(db, engine)) == order.call(rows), "Default archive changed active holiday table")
    reject(/Choose HOLIDAY_CATALOG/) { write.call(db, engine, rows, commit: true, restore: true) }
    reject(/has no holiday/) { write.call(db, engine, rows, commit: true, restore: true, catalog: "d" * 32) }
    reject(/another native profile/) { write.call(db, engine, rows, commit: true, restore: true, catalog: "e" * 32) }
    db.query("UPDATE {prefix}settings SET value='1' WHERE variable='cal_enabled'")
    reject(/Disable the native calendar/) { write.call(db, engine, rows, commit: true, restore: true, catalog: catalog) }
    db.query("DELETE FROM {prefix}settings WHERE variable='cal_enabled'")
    reject(/Disable the native calendar/) { write.call(db, engine, rows, commit: true, restore: true, catalog: catalog) }
    db.insert("settings", variable: "cal_enabled", value: "0")
    trial = write.call(db, engine, rows.reverse, commit: false, restore: true, catalog: catalog)
    counts = { catalog: catalog, inserted: 6, matched: 2, conflicts: 9, skipped: 10 }
    check(trial.last == counts, "Unexpected holiday decisions #{trial.last.inspect}")
    check(live.call == initial && order.call(read.call(db, engine)) == order.call(rows), "Trial retained a native holiday or changed archive")
    check(write.call(db, engine, rows, commit: false, restore: true, catalog: catalog) == trial, "Approval changed despite equivalent package and rollback")
    db.query("UPDATE {prefix}settings SET value='0' WHERE variable='cal_showholidays'")
    check(write.call(db, engine, rows, commit: false, restore: true, catalog: catalog).first != trial.first, "Calendar settings not bound to approval")
    db.query("UPDATE {prefix}settings SET value='1' WHERE variable='cal_showholidays'")
    db.insert("calendar_holidays", event_date: "2028-12-01", title: "Independent fixture")
    extra_id = live.call.last.first
    check(write.call(db, engine, rows, commit: false, restore: true, catalog: catalog).first != trial.first, "Native holiday snapshot not bound to approval")
    db.query("DELETE FROM {prefix}calendar_holidays WHERE id_holiday=#{extra_id}")
    applied = write.call(db, engine, rows, commit: true, restore: true, catalog: catalog)
    check(applied == trial, "Trial and confirmed approval differed after rollback")
    current = live.call
    check(current.take(initial.size) == initial, "Destination holiday rows were modified")
    additions = current.drop(initial.size).map { |record| record.drop(1) }.sort
    expected = [["#{native_year}-02-29", "Leap club day"], ["2019-04-21", "Easter"], ["2020-04-12", "Easter"],
      ["2020-04-12", "Club anniversary"], ["2030-07-14", "Club &amp; café &quot;Day&quot;"], ["2004-02-29", "Past exact leap date"]].sort
    check(additions == expected, "Incorrect inserted holiday dates or native title encoding")
    check(settings.call == initial_settings && events.call == initial_events && policy.call == initial_permissions, "Restoration changed settings, private events or permissions")
    check(order.call(read.call(db, engine)) == order.call(rows), "Original archive changed after restoration")
    replay = write.call(db, engine, rows, commit: true, restore: true, catalog: catalog)
    check(replay.last == counts.merge(inserted: 0, matched: counts[:inserted] + counts[:matched]) && live.call == current, "Replay added duplicate holidays")
    check(replay.first != applied.first, "Replay decision was not bound to approval")
    source_rows = read.call(db, engine, capture: true)
    check(source_rows.count { |record| record["catalog"] == catalog } == selected.size, "Fresh capture replaced original catalog")
    added_native = source_rows.select { |record| record["engine"] == engine && record["kind"] == "holiday" }
    check(added_native.size == current.size, "Fresh native holiday capture lost restored rows")
    puts "#{engine}: archive/default/rollback/translation/conflict/approval/replay/privacy passed (#{counts.reject { |key, _| key == :catalog }.values.join('/')})"
  end
  db = make_db.call("mybb18", "unsupported")
  row = record("smf21", "b" * 32, "holiday", 1, "event_date" => "1004-01-01", "title" => "Holiday")
  reject(/unavailable for this native profile/) { write.call(db, "mybb18", [row], commit: true, restore: true, catalog: "b" * 32) }
  check(read.call(db, "mybb18").empty?, "Unsupported restoration wrote archive unexpectedly")
ensure
  connection.close
end
