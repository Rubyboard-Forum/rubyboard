#!/usr/bin/env ruby
# Standalone sanction classifier checks. With an engine and disposable native
# prefix, also verify physical rows, transaction rollback and issue stability.
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_ban_plan"

NOW = Time.now.to_i
START = NOW - 60
ENDS = NOW + 3600

def ban(table, member, data, starts: START, ends: 0, active: true)
  { "type" => "access_ban", "table" => table, "member" => member, "starts" => starts,
    "ends" => ends, "active" => active, "data" => data }
end

def phpban(member, exclude: 0, ends: 0, active: exclude.zero?, ip: "", email: "", top_member: member, starts: START)
  ban("banlist", top_member, { "ban_userid" => member, "ban_exclude" => exclude,
    "ban_start" => starts, "ban_end" => ends, "ban_ip" => ip, "ban_email" => email }, starts: starts, ends: ends, active: active)
end

def smf_group(id, scope, ends: nil)
  flags = BoardMove::NativeBanPlan::FULL.transform_values { 0 }.merge(scope)
  ban("ban_groups", 0, { "id_ban_group" => id, "ban_time" => START, "expire_time" => ends }.merge(flags), ends: ends.to_i, active: false)
end

def smf_item(member, id, ends: 0, modern: true, **raw)
  ip = if modern
    { "ip_low" => nil, "ip_high" => nil }
  else
    BoardMove::NativeBanPlan::LEGACY_IP.to_h { |key| [key, 0] }
  end
  ban("ban_items", member, { "id_member" => member, "id_ban_group" => id, "hostname" => "", "email_address" => "" }.merge(ip).merge(raw.transform_keys(&:to_s)), ends: ends)
end

def wrap(row, member: nil, source: "synthetic-origin")
  data = { "source" => source, "record_json" => JSON.generate(row) }
  if member
    ban("previous_import", member, data, starts: row.fetch("starts"), ends: row.fetch("ends"), active: true)
  else
    { "type" => "access_rule", "table" => "previous_import", "data" => data }
  end
end

def mybb_group(gid, **grants)
  data = BoardMove::NativeBanPlan::MYBB_DENIES.to_h { |flag| [flag, 0] }.merge(grants.transform_keys(&:to_s))
  { "type" => "access_group", "table" => "usergroups", "id" => gid, "name" => "Native group", "data" => data.merge("gid" => gid, "isbannedgroup" => 1) }
end

def mybb_member(member, gid, additional: "")
  { "type" => "access_member", "table" => "users", "active" => true, "member" => member, "group" => gid,
    "data" => { "uid" => member, "usergroup" => gid, "additionalgroups" => additional, "displaygroup" => 0 } }
end

def mybb_ban(member, gid, ends: 0)
  ban("banned", member, { "uid" => member, "gid" => gid, "dateline" => START, "lifted" => ends }, ends: ends)
end

def plan(rows, engine)
  BoardMove::NativeBanPlan.new(rows, engine, now: NOW)
end

def expect_members(rows, expected, engine = "phpbb33")
  found = plan(rows, engine).restrictions.map { |r| r.row.fetch("member") }.sort
  raise "Unexpected sanctions for #{engine}: #{found.inspect} expected #{expected.inspect}" unless found == expected.sort
end

# Direct-user exclusions apply even though their source rows are inactive in
# the package. Address exclusions have uncertain membership, so they also hold.
expect_members([phpban(1), phpban(1, exclude: 1), phpban(2)], [2])
expect_members([phpban(1), phpban(0, exclude: 1, ip: "192.0.2.*"), phpban(2)], [])
expect_members([phpban(1), phpban(0, exclude: 1, email: "*@example.test")], [])
expect_members([phpban(1), phpban(1, exclude: 1, ends: NOW - 1)], [1])
expect_members([phpban(1), phpban(1, exclude: 1, starts: NOW + 300)], [])
expect_members([phpban(1, exclude: 1, active: true), phpban(2, ip: "192.0.2.1")], [])
expect_members([phpban(1).tap { |row| row["data"].delete("ban_exclude") }], [])
expiring = [phpban(1, ends: NOW + 1)]
raise "Expired sanction did not change rehearsal evidence" unless plan(expiring, "phpbb33").issues.empty? &&
  BoardMove::NativeBanPlan.new(expiring, "phpbb33", now: NOW + 1).issues.any?
expect_members([wrap(phpban(1), member: 11), wrap(phpban(1, exclude: 1)), wrap(phpban(1), member: 12, source: "distinct")], [12])
expect_members([wrap(wrap(phpban(1), member: 11), member: 111), wrap(wrap(phpban(1, exclude: 1)))], [])
expect_members([wrap(phpban(1), member: 11).tap { |row| row["ends"] = ENDS }], [])
expect_members([wrap(phpban(1), member: 11), wrap(phpban(2, exclude: 1)).tap { |row| row["data"]["record_json"] = "{" }], [])

scoped = [smf_group(1, { "cannot_post" => 1 }), smf_item(21, 1),
  smf_group(2, { "cannot_login" => 1 }, ends: ENDS), smf_item(21, 2, ends: ENDS, modern: false),
  smf_group(3, { "cannot_access" => 1 }), smf_item(22, 3),
  smf_group(4, { "cannot_access" => 1 }, ends: 0), smf_item(23, 4),
  smf_group(5, { "cannot_access" => 1 }), smf_item(24, 5, email_address: "*@example.test"),
  smf_item(25, 5, ip_low: "hex:c0000201"), smf_item(26, 6),
  smf_group(7, { "cannot_post" => 1, "cannot_register" => 1 }), smf_item(27, 7),
  smf_item(28, 5, modern: false, ip_low1: 192), smf_item(29, 5, hostname: "host.example.test")]
%w[smf20 smf21].each do |engine|
  expect_members(scoped, [21, 21, 22, 27], engine)
  exact = plan(scoped, engine).restrictions.select { |r| r.row["member"] == 21 }.map { |r| [r.flags.values, r.row["ends"]] }.sort
  raise "Independent SMF ban scope or expiry lost" unless exact == [[[0, 0, 1, 0], 0], [[0, 1, 0, 0], ENDS]]
end
%w[phpbb30 phpbb31 phpbb32 phpbb33 mybb18].each { |engine| expect_members(scoped, [22], engine) }
expect_members([wrap(smf_group(3, { "cannot_access" => 1 })), wrap(smf_item(22, 3), member: 122)], [122])
expect_members([wrap(smf_group(3, { "cannot_access" => 1 }), source: "distinct"), wrap(smf_item(22, 3), member: 122)], [])
expect_members([smf_group(3, { "cannot_access" => 1 }), smf_group(3, { "cannot_login" => 1 }), smf_item(22, 3)], [])

rubyban = ban("members", 31, { "reason" => "Synthetic", "kind" => "ban" })
expect_members([rubyban, ban("fixture", 32, {}), ban("members", 33, { "reason" => nil, "kind" => "lift" })], [31])
mybb = [mybb_group(7), mybb_group(8, canview: 1), mybb_member(41, 7), mybb_ban(41, 7),
  mybb_member(42, 8), mybb_ban(42, 8), mybb_member(43, 7, additional: "8"), mybb_ban(43, 7),
  mybb_member(44, 9), mybb_ban(44, 9), mybb_member(45, 7, additional: "7"), mybb_ban(45, 7)]
expect_members(mybb, [41, 45])
expect_members([wrap(mybb_group(7)), wrap(mybb_member(41, 7)), wrap(mybb_ban(41, 7), member: 141)], [141])
puts "Sanction scope, exclusions, dates, native evidence and nested origins verified"

exit if ARGV.empty?
require "trilogy"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move/native_access_target"
require_relative "../../lib/board_move/native_accounts"
abort "Set DISPOSABLE_TEST=yes for an empty disposable target prefix" unless ENV["DISPOSABLE_TEST"] == "yes"
engine, prefix = ARGV
abort "Choose a supported engine and disposable prefix" unless BoardMove::ENGINES.include?(engine) && prefix && !prefix.empty?
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
php = engine.start_with?("phpbb")
smf = engine.start_with?("smf")
member_table = smf ? "members" : "users"
ban_tables = php ? %w[banlist] : smf ? %w[ban_groups ban_items] : %w[banned]
([member_table] + ban_tables).each do |table|
  abort "Fixture prefix is not empty" unless db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0).zero?
end
db.query("ALTER TABLE {prefix}#{member_table} AUTO_INCREMENT=10")

rows = [rubyban, phpban(1), phpban(1, exclude: 1), phpban(2), *scoped]
# MyBB historical evidence source rows are nested archival rows in a migrated
# RubyBoard package. Preserve their ID space and avoid creating native groups.
rows.concat(mybb.map { |row| row["type"] == "access_ban" ? wrap(row, member: row["member"]) : wrap(row) })
ids = rows.filter_map { |row| row["member"] if row["member"].to_i.positive? }.uniq
members = nil
db.snapshot(write: true, commit: true) do
  unless php || smf
    denies = BoardMove::NativeBanPlan::MYBB_DENIES.to_h { |flag| [flag.to_sym, 0] }
    db.insert("usergroups", **denies, gid: 7, title: "Synthetic banned group", description: "", disporder: 0, isbannedgroup: 1)
  end
  accounts = BoardMove::NativeAccounts.new(db, engine, "synthetic#{'x' * 40}")
  ids.each { |id| accounts.add("id" => id, "name" => "Member#{id}", "time" => START) }
  members = accounts.ids
end

expected = plan(rows, engine).restrictions.map { |restriction| [members.fetch(restriction.row["member"]), restriction] }
issues = 2.times.map do |attempt|
  migration = BoardMove::NativeAccessTarget.new(db, engine)
  rows.each { |row| migration.add(row) }
  db.require_transactional!(migration.tables)
  recorded = []
  db.snapshot(write: true, commit: attempt == 1) do
    migration.apply!(members: members, forums: {}, issues: recorded)
    if php
      physical = db.query("SELECT ban_userid,ban_start,ban_end,ban_exclude,ban_ip,ban_email FROM {prefix}banlist ORDER BY ban_userid").rows
      desired = expected.map { |member, r| [member, r.row["starts"], r.row["ends"], 0, "", ""] }.sort
    elsif smf
      physical = db.query("SELECT id_member,ban_time,expire_time,cannot_access,cannot_login,cannot_post,cannot_register,hostname,email_address FROM {prefix}ban_groups JOIN {prefix}ban_items USING (id_ban_group) ORDER BY id_member, cannot_login").rows
      desired = expected.map { |member, r| [member, r.row["starts"], (r.row["ends"].zero? ? nil : r.row["ends"]), *r.flags.values_at(*BoardMove::NativeBanPlan::SMF_FLAGS), "", ""] }.sort_by { |row| [row[0], row[4]] }
    else
      physical = db.query("SELECT uid,dateline,lifted,gid FROM {prefix}banned ORDER BY uid").rows
      desired = expected.map { |member, r| [member, r.row["starts"], r.row["ends"], 7] }.sort
    end
    raise "Native sanction representation differs" unless physical == desired
  end
  if attempt.zero?
    raise "Rehearsal left bans behind" unless ban_tables.all? { |table| db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0).zero? }
  end
  recorded
end
raise "Review issue aggregate changed between rehearsal and apply" unless issues[0] == issues[1]
raise "Unrepresentable sanction was not reported" unless issues[0].any? { |issue| issue["reason"].include?("scope uncertain") }
puts "#{engine}: native sanction rows, independent scope and expiry, rollback and stable review issues verified"
connection.close
