#!/usr/bin/env ruby
# Use the downloaded stock installer table definition, no native data or PHP
# request execution. Requires a disposable socket-only MariaDB laboratory.
require "set"
require "securerandom"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/mybb_buddy_requests"

abort "Choose a disposable socket-only lab" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
installer = File.read(ENV.fetch("MYBB_TABLES"))
stock = installer[/CREATE TABLE mybb_buddyrequests \(.*?\) ENGINE=MyISAM;/m]
abort "Expected the stock MyBB buddyrequests installer definition" unless stock
options = { socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"), encoding: "utf8mb4",
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]) }
admin = Trilogy.new(**options, database: ENV.fetch("DB_NAME"))
abort "Use a private socket-only database server" unless admin.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_buddy41_#{SecureRandom.hex(6)}"
admin.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
connection = Trilogy.new(**options, database: schema)

Adapter = BoardMove::MybbBuddyRequests

def check(value, error)
  raise error unless value
end

def invalid
  yield
  raise "Malformed buddy request metadata accepted"
rescue BoardMove::Invalid
  # Expected rejection.
end

def table(db, stock)
  db.query(stock.sub("CREATE TABLE mybb_buddyrequests", "CREATE TABLE {prefix}buddyrequests"))
end

def add(db, id, member, peer, date)
  db.insert("buddyrequests", id: id, uid: member, touid: peer, date: date)
end

begin
  issues = []
  issue = ->(kind, id, text) { issues << [kind, id, text] }
  members = [1, 2, Adapter::UINT, Adapter::MEMBER_ID_MAX, Adapter::MEMBER_ID_MAX + 1].to_set
  invalid { Adapter.new(nil, "phpbb33", issue: issue) }
  [{"date"=>nil}, {"date"=>false}, {"date"=>"0"}, {"date"=>-1}, {"date"=>Adapter::UINT + 1},
    {"date"=>0, "status"=>1}, {date: 0}, [], nil].each do |fields|
    invalid { Adapter.validate!(fields, "mybb18") }
  end
  invalid { Adapter.validate!({ "date" => 0 }, "smf21") }
  [0, Adapter::UINT].each do |date|
    fields = { "date" => date }
    check(Adapter.validate!(fields, "mybb18") == fields, "Stock date boundary changed")
  end

  db = BoardTransfer::Database.new(connection, "none_")
  check(Adapter.new(db, "mybb18", issue: issue).each(members: members).to_a.empty? && issues.empty?, "Absent table emitted data or warning")
  db = BoardTransfer::Database.new(connection, "stock_")
  table(db, stock)
  connection.query("SET SESSION sql_mode=CONCAT_WS(',', NULLIF(@@session.sql_mode,''),'NO_AUTO_VALUE_ON_ZERO')")
  add(db, 0, 1, 2, 0)
  add(db, 1, 1, 2, 0)
  add(db, 2, 2, 1, 123)
  add(db, 3, 1, 2, 123)
  (4..525).each { |id| add(db, id, 1, 2, id) }
  add(db, 526, 9, 2, 1)
  add(db, 527, 1, 9, 1)
  add(db, 528, 1, 1, 1)
  add(db, 529, 0, 2, 1)
  add(db, 530, 2, 0, 1)
  add(db, Adapter::UINT, Adapter::UINT, 2, Adapter::UINT)
  before = db.query("SELECT * FROM {prefix}buddyrequests ORDER BY id").rows
  adapter = Adapter.new(db, "mybb18", issue: issue)
  rows = adapter.each(members: members).to_a
  check(rows.size == 526 && rows.map { |r| r["origin_id"] } == (1..525).to_a + [Adapter::UINT], "Missing, repeated or unsorted request across batch boundaries")
  check(rows.first == { "member"=>1, "peer"=>2, "origin_id"=>1, "fields"=>{"date"=>0} }, "Sender, recipient or unknown date changed")
  check(rows[1] == { "member"=>2, "peer"=>1, "origin_id"=>2, "fields"=>{"date"=>123} }, "Reciprocal request changed")
  check(rows[2].values_at("member", "peer", "fields") == [1, 2, {"date"=>123}], "Duplicate sender/recipient origin was collapsed")
  check(rows.last["member"] == Adapter::UINT && rows.last.dig("fields", "date") == Adapter::UINT, "Unsigned native ID/date capped incorrectly")
  check(issues.map { |kind, id, _| [kind, id] } == [0,526,527,528,529,530].map { |id| ["inbox_record", id] }, "Invalid/excluded requests not reported")
  check(db.query("SELECT * FROM {prefix}buddyrequests ORDER BY id").rows == before, "Adapter wrote to stock requests")
  issues.clear
  check(adapter.each(members: Set.new).to_a.empty? && issues.size == before.size, "Unretained participants became eligible")
  issues.clear

  # The 1.8.0 upgrade30.php used BIGINT unsigned uid/touid before
  # upgrade35.php narrowed them to stock int. Test the original shape too.
  legacy = BoardTransfer::Database.new(connection, "legacy_")
  table(legacy, stock.gsub(/\b(uid|touid) int unsigned/, '\1 bigint(30) unsigned'))
  add(legacy, 1, Adapter::MEMBER_ID_MAX, 2, 7)
  add(legacy, 2, Adapter::MEMBER_ID_MAX + 1, 2, 8)
  data = Adapter.new(legacy, "mybb18", issue: issue).each(members: members).to_a
  check(data.one? && data.first["member"] == Adapter::MEMBER_ID_MAX && issues.map { |r| r[1] } == [2], "Legacy wide IDs were not bounded")
  issues.clear

  ["ADD status TINYINT NOT NULL DEFAULT 0", "MODIFY `date` VARCHAR(12) NOT NULL", "MODIFY `date` INT UNSIGNED NULL", "DROP PRIMARY KEY, MODIFY id INT UNSIGNED NOT NULL"].each_with_index do |alter, index|
    invalid_db = BoardTransfer::Database.new(connection, "bad#{index}_")
    table(invalid_db, stock)
    add(invalid_db, 1, 1, 2, 12)
    invalid_db.query("ALTER TABLE {prefix}buddyrequests #{alter}")
    check(Adapter.new(invalid_db, "mybb18", issue: issue).each(members: members).to_a.empty?, "Unknown native schema emitted records")
    check(issues.size == 1 && issues.first.take(2) == ["inbox_record", 0], "Missing generic schema issue")
    issues.clear
  end
  puts "MyBB 1.8 stock MyISAM buddyrequests: 526 exact pending records across pages, legacy wide IDs, invalid participants and schema omissions, no native row changes"
ensure
  connection.close
  admin.query("DROP DATABASE #{schema}")
  admin.close
end
