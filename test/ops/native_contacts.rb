#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX for fresh synthetic tables.
# TEMPLATE_PREFIX refers to a disposable stock installation on that socket.
# Only table definitions are copied. No requests, emails or alerts are sent.
#   DISPOSABLE_TEST=yes ruby test/ops/native_contacts.rb phpbb33
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_contacts"

engine = ARGV.fetch(0)
abort "Choose a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(engine)
prefix, template = ENV.fetch("PREFIX"), ENV.fetch("TEMPLATE_PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use an unused prefix and a local socket" unless [prefix, template].all? { |s| /\A[A-Za-z0-9_]{1,34}\z/.match?(s) } &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
abort "Use a fresh prefix" unless db.table_names.empty?
php = engine.start_with?("phpbb")
mybb = engine == "mybb18"
table, key = if php
  %w[users user_id]
elsif mybb
  %w[users uid]
else
  %w[members id_member]
end
db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB, AUTO_INCREMENT=10")
if php
  db.query("CREATE TABLE {prefix}zebra LIKE #{template}zebra")
  db.query("ALTER TABLE {prefix}zebra ENGINE=InnoDB")
  db.query("CREATE TABLE {prefix}privmsgs_rules (user_id INT) ENGINE=InnoDB")
elsif mybb
  db.query("CREATE TABLE {prefix}buddyrequests (uid INT,touid INT) ENGINE=InnoDB")
end
issues = []
report = lambda do |kind, id, reason|
  raise "Unsafe contact issue" unless kind == "contact" && id.is_a?(Integer) &&
    reason.is_a?(String) && !reason.empty? && !reason.match?(/\d|Secret|example/)
  issues << id
end
adapter = BoardMove::NativeContacts.new(db, engine)
accounts = BoardMove::NativeAccounts.new(db, engine, "cafefeed1234")
db.snapshot(write: true, commit: true) do
  (php ? 260 : 10).times do |index|
    accounts.add("id" => index + 1, "name" => "Synthetic#{index}", "time" => 1)
  end
end
ids = accounts.ids.values
owner, peer, ignored, excluded, staff, active, foreign, visible, missing, other = ids
included = ids.to_set - [excluded, missing]
read = -> { adapter.read(members: included, issue: report).to_a }
write = ->(id, peers) { adapter.write(member: id, peers: peers, issue: report) }
snapshot = -> { db.query("SELECT * FROM {prefix}#{table} ORDER BY #{key}").rows }
if php
  db.update("users", key, staff, user_type: 3)
  db.update("users", key, active, user_type: 0)
  db.update("users", key, foreign, user_email: "rb-cafefeed1111-7@example.invalid")
  db.update("users", key, visible, user_allow_viewonline: 1)
  db.update("users", key, other, user_type: 2)
  [peer, excluded, staff, missing, owner, other].each do |id|
    db.insert("zebra", user_id: owner, zebra_id: id, friend: 1, foe: 0)
  end
  db.insert("zebra", user_id: owner, zebra_id: ignored, friend: 1, foe: 1)
  db.insert("zebra", user_id: owner, zebra_id: active, friend: 2, foe: 0)
  db.insert("zebra", user_id: peer, zebra_id: active, friend: 1, foe: 0)
  raise "Unsafe phpBB contacts" unless read.call == [[owner, peer], [owner, staff], [peer, active]] && issues.uniq == [owner]
  db.query("DELETE FROM {prefix}zebra")
  db.insert("zebra", user_id: owner, zebra_id: ignored, friend: 0, foe: 1)
  original = snapshot.call
  issues.clear
  db.snapshot(write: true) do
    write.call(owner, [peer, peer, ignored, staff, active, foreign, visible, owner, false, "12", 1, 0] + ids.drop(10))
    expected = ([peer] + ids.drop(10)).map { |id| [owner, id] }
    raise "Wrong direction, account or page" unless read.call == expected && issues.uniq == [owner]
    raise "Foe changed" unless db.query("SELECT friend,foe FROM {prefix}zebra WHERE zebra_id=#{ignored}").rows == [[0, 1]]
    issues.clear
    write.call(active, [owner])
    write.call(staff, [owner])
    db.insert("privmsgs_rules", user_id: peer)
    write.call(peer, [owner])
    raise "Existing account or rule affected" unless issues == [active, staff, peer] && read.call == expected
    raise "Profile changed" unless snapshot.call == original
  end
  raise "Rollback failure" unless read.call.empty?
  db.snapshot(write: true, commit: true) { write.call(owner, [peer]) }
  raise "Commit failure" unless read.call == [[owner, peer]]
else
  list, ignore = mybb ? %w[buddylist ignorelist] : %w[buddy_list pm_ignore_list]
  db.insert("buddyrequests", uid: owner, touid: other) if mybb
  values = [peer, peer, owner, ignored, excluded, 0, -1, "1_2", "+13", "012", "Secret", " 14", 999999, staff].join(",")
  db.update(table, key, owner, list => values, ignore => ignored.to_s)
  db.update(table, key, peer, list => active.to_s)
  db.update(table, key, staff, mybb ? { usergroup: 4 } : { is_activated: 1, id_group: 1 })
  raise "Wrong directional contacts" unless read.call == [[owner, peer], [owner, staff], [peer, active]] && issues == [owner, owner]
  issues.clear
  before = snapshot.call
  db.snapshot(write: true, commit: true) do
    write.call(active, [owner, peer])
    write.call(peer, [])
  end
  raise "Private contact activated" unless issues == [active] && snapshot.call == before
  raise "Buddy request changed" if mybb && db.query("SELECT * FROM {prefix}buddyrequests").rows != [[owner, other]]
end
owners = Set[owner, peer, 0, "11", 999999]
raise "Wrong owner exclusions" unless adapter.ignored_pairs(owners: owners) == { owner => Set[ignored], peer => Set.new }
db.snapshot(write: true) do
  if php
    db.insert("zebra", user_id: owner, zebra_id: active, friend: 0, foe: 2)
    db.insert("zebra", user_id: peer, zebra_id: ignored, friend: 0, foe: 1)
  else
    db.update(table, key, owner, ignore => "#{ignored},1_2")
    db.update(table, key, peer, ignore => ignored.to_s)
  end
  raise "Unverified exclusions restored" unless adapter.ignored_pairs(owners: owners) == { peer => Set[ignored] }
end
if php
  db.query("ALTER TABLE {prefix}zebra DROP COLUMN foe")
else
  db.query("ALTER TABLE {prefix}#{table} DROP COLUMN #{ignore}")
end
unknown = BoardMove::NativeContacts.new(db, engine)
raise "Incomplete schema treated as empty" unless unknown.ignored_pairs(owners: owners).empty?
puts "#{engine}: directional contacts, ignored and missing peers, restricted accounts and private fallback passed"
