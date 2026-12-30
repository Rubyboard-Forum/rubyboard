#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and a fresh PREFIX in a private lab.
# Optional DB_PASSWORD_FILE. No native board installation is needed.
#   DISPOSABLE_TEST=yes ruby test/ops/native_message_policy.rb
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_message_policy"

abort "Choose a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.empty?
prefix = ENV.fetch("PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use an unused prefix and a local socket" unless /\A[A-Za-z0-9_]{1,28}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a fresh prefix" unless BoardTransfer::Database.new(connection, prefix).table_names.empty?

def fixture(db, engine)
  case engine
  when /^phpbb/
    db.query("CREATE TABLE {prefix}config (config_name VARCHAR(255), config_value VARCHAR(255)) ENGINE=InnoDB")
    db.insert("config", config_name: "allow_privmsg", config_value: "1")
    db.query("CREATE TABLE {prefix}users (user_id INT PRIMARY KEY, user_type TINYINT DEFAULT 1,
      user_allow_pm TINYINT, user_notify_pm TINYINT DEFAULT 0, user_allow_viewonline TINYINT DEFAULT 0) ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}users (user_id,user_type,user_allow_pm) VALUES (2,1,1),(3,1,0),(4,1,NULL),
      (5,1,2),(6,0,1),(7,1,1),(502,1,1)")
    %w[users user_id user_allow_pm config config_name config_value allow_privmsg]
  when "mybb18"
    db.query("CREATE TABLE {prefix}settings (name VARCHAR(255), value TEXT) ENGINE=InnoDB")
    db.insert("settings", name: "enablepms", value: "1")
    db.insert("settings", name: "allowbuddyonly", value: "1")
    db.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, usergroup INT DEFAULT 7, receivepms TINYINT,
      receivefrombuddy TINYINT, buddylist TEXT, ignorelist TEXT, invisible TINYINT DEFAULT 1) ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}users (uid,usergroup,receivepms,receivefrombuddy,buddylist) VALUES
      (2,7,1,0,''),(3,7,0,0,''),(4,7,1,1,'2'),(5,7,1,1,''),(6,2,1,0,''),(7,7,1,0,'2'),(8,7,1,5,''),(502,7,1,0,'')")
    %w[users uid receivepms settings name value enablepms]
  else
    db.query("CREATE TABLE {prefix}settings (variable VARCHAR(255), value TEXT) ENGINE=InnoDB")
    db.insert("settings", variable: "enable_buddylist", value: "1")
    db.query("CREATE TABLE {prefix}members (id_member INT PRIMARY KEY, is_activated TINYINT DEFAULT 10,
      pm_receive_from TINYINT, pm_ignore_list TEXT NULL, buddy_list TEXT, show_online TINYINT DEFAULT 0) ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}members (id_member,is_activated,pm_receive_from,pm_ignore_list) VALUES
      (2,10,1,'7'),(3,10,3,NULL),(4,10,2,NULL),(5,10,4,''),(6,1,1,''),(7,10,0,''),(8,10,1,NULL),(502,10,1,'')")
    %w[members id_member pm_receive_from settings variable value enable_buddylist]
  end
end

BoardMove::ENGINES.each do |engine|
  db = BoardTransfer::Database.new(connection, "#{prefix}#{engine}_")
  table, key, flag, settings, name, value, switch = fixture(db, engine)
  adapter = -> { BoardMove::NativeMessagePolicy.new(db, engine) }
  smf = engine.start_with?("smf")
  issues = []
  report = lambda do |kind, id, reason|
    raise "Unsafe message policy issue" unless kind == "message_policy" && id.is_a?(Integer) &&
      reason.is_a?(String) && !reason.empty? && !reason.match?(/\d|Secret/)
    issues << id
  end
  policy = adapter.call
  read = ->(ids) { policy.read(members: ids.to_set, issue: report).to_h }
  write = ->(id, allowed) { policy.write(member: id, allowed: allowed, issue: report) }
  rows = -> { db.query("SELECT * FROM {prefix}#{table} ORDER BY #{key}").rows }
  original = rows.call
  db.snapshot do
    raise "Unexpected #{engine} preferences" unless read.call([2, 3, 4, 5, 7]) ==
      { 2 => true, 3 => false, 4 => false, 5 => false, 7 => true }
    raise "Missing policy issues" unless issues == (smf ? [3, 4, 5] : [4, 5])
    issues.clear
    large = read.call(2..502)
    raise "Missing page or guessed unknown account" unless large.size == 501 && large[502] && large[450] == false && issues.include?(450)
    raise "Unrecognized secondary switch" if engine == "mybb18" && large[8]
    raise "SMF NULL ignores" if smf && !large[8]
  end
  issues.clear
  db.snapshot(write: true) do
    write.call(2, false)
    write.call(3, true)
    write.call(6, false)
    write.call(500, true)
    raise "Destination guard failed" unless issues == [6, 500]
    raise "Wrong output" unless read.call([2, 3, 6]) == { 2 => false, 3 => true, 6 => true }
    expected = original.map(&:dup)
    index = db.query("SELECT * FROM {prefix}#{table} LIMIT 0").fields.index(flag)
    expected[0][index] = smf ? 3 : 0
    expected[1][index] = 1
    raise "Unexpected native mutation" unless rows.call == expected
  end
  raise "Rollback failed" unless rows.call == original

  db.snapshot(write: true) do
    db.query("UPDATE {prefix}#{settings} SET #{value}='0' WHERE #{name}='#{switch}'")
    policy = adapter.call
    issues.clear
    raise "Disabled site" unless read.call([2, 7]) == { 2 => false, 7 => smf } && issues == (smf ? [2] : [2, 7])
    write.call(2, true)
    actual = db.query("SELECT #{flag} FROM {prefix}#{table} WHERE #{key}=2").rows.dig(0, 0)
    raise "Disabled site reopened" unless actual == (smf ? 3 : 0) && issues.last == 2
  end
  if engine == "mybb18"
    db.snapshot(write: true) do
      db.query("UPDATE {prefix}settings SET value='0' WHERE name='allowbuddyonly'")
      policy = adapter.call
      issues.clear
      raise "Buddy-only intent lost" unless read.call([2, 4, 5]) == { 2 => true, 4 => false, 5 => false } && issues == [4, 5]
    end
  end
  ["UPDATE {prefix}#{settings} SET #{value}='Secret'",
   "INSERT INTO {prefix}#{settings} SELECT * FROM {prefix}#{settings}",
   "DELETE FROM {prefix}#{settings}"].each do |change|
    db.snapshot(write: true) do
      db.query(change)
      policy = adapter.call
      issues.clear
      raise "Unverified site" unless read.call([2]) == { 2 => false } && issues == [2]
      write.call(2, true)
      actual = db.query("SELECT #{flag} FROM {prefix}#{table} WHERE #{key}=2").rows.dig(0, 0)
      raise "Missing site policy failed open" unless actual == (smf ? 3 : 0) && issues == [2, 2]
    end
  end

  policy = adapter.call
  db.snapshot(write: true, commit: true) { write.call(2, false) }
  raise "Restriction not persisted" unless read.call([2]) == { 2 => false }
  if smf || engine == "mybb18"
    secondary = smf ? "pm_ignore_list" : "receivefrombuddy"
    db.query("ALTER TABLE {prefix}#{table} DROP COLUMN #{secondary}")
    policy = adapter.call
    issues.clear
    raise "Missing secondary setting" unless read.call([7]) == { 7 => false }
    db.snapshot(write: true) do
      write.call(7, true)
      actual = db.query("SELECT #{flag} FROM {prefix}#{table} WHERE #{key}=7").rows.dig(0, 0)
      raise "Missing secondary failed open" unless issues == [7, 7] && actual == (smf ? 3 : 0)
    end
  end
  guard = smf ? "is_activated" : (engine == "mybb18" ? "usergroup" : "user_type")
  db.query("ALTER TABLE {prefix}#{table} DROP COLUMN #{guard}")
  policy = adapter.call
  issues.clear
  saved = rows.call
  db.snapshot(write: true) do
    write.call(7, false)
    raise "Missing account guard" unless issues == [7] && rows.call == saved
  end
  db.query("ALTER TABLE {prefix}#{table} DROP COLUMN #{flag}")
  policy = adapter.call
  issues.clear
  raise "Missing member policy" unless read.call([7]) == { 7 => false }
  db.snapshot(write: true) { write.call(7, true) }
  raise "Missing column unreported" unless issues == [7, 7]
  puts "#{engine}: incoming PM preferences, restrictions, rollback and disabled account guard passed"
end
