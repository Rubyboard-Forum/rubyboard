#!/usr/bin/env ruby
# Use empty disposable copies of the native tables. The command modifies only
# the supplied source and target prefixes in the explicitly named lab database.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_access_source"
require_relative "../../lib/board_move/native_access_target"

abort "Set DISPOSABLE_TEST=yes for a test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine, source_prefix, target_prefix = ARGV
abort "Choose a supported engine and distinct disposable prefixes" unless BoardMove::ENGINES.include?(engine) && source_prefix != target_prefix
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"), encoding: "utf8mb4")
source = BoardTransfer::Database.new(connection, source_prefix)
target = BoardTransfer::Database.new(connection, target_prefix)
php = engine.start_with?("phpbb")
smf = engine.start_with?("smf")
group_table, group_id, group_name = php ? %w[groups group_id group_name] : smf ? %w[membergroups id_group group_name] : %w[usergroups gid title]
account_table, account_key = smf ? %w[members id_member] : php ? %w[users user_id] : %w[users uid]
acl_table = php ? "acl_groups" : smf ? "board_permissions" : "forumpermissions"

# Refuse to run against populated account or group tables.
[source, target].each do |db|
  [group_table, account_table].each do |table|
    abort "Fixture prefix is not empty" unless db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0).zero?
  end
  db.query("ALTER TABLE {prefix}#{group_table} AUTO_INCREMENT=10")
  db.query("ALTER TABLE {prefix}#{account_table} AUTO_INCREMENT=10")
end

def access_group
  { "type" => "access_group", "table" => "fixture", "id" => 10, "name" => "Officers", "data" => {} }
end

def access_member(member)
  { "type" => "access_member", "table" => "fixture", "member" => member, "group" => 10, "active" => true, "data" => {} }
end

def direct_ban(member, starts, ends)
  { "type" => "access_ban", "table" => "members", "member" => member, "starts" => starts,
    "ends" => ends, "active" => true, "data" => { "kind" => "ban", "reason" => "Synthetic restriction" } }
end

def native_accounts(db, engine)
  accounts = BoardMove::NativeAccounts.new(db, engine, "fixture#{'x' * 40}")
  %w[Ordinary Banned].each_with_index do |name, i|
    accounts.add({ "id" => i + 1, "name" => name, "time" => Time.now.to_i - 60 })
  end
  accounts.ids
end

def capture(db, engine)
  rows = []
  package = Object.new
  package.define_singleton_method(:add) { |kind, **row| rows << JSON.parse(JSON.generate(row.merge(type: kind))) }
  db.snapshot { BoardMove::NativeAccessSource.new(db, engine).write(package) }
  rows
end

now = Time.now.to_i
source_ids = nil
source.snapshot(write: true, commit: true) do
  if !php && !smf
    denies = BoardMove::NativeBanPlan::MYBB_DENIES.to_h { |flag| [flag.to_sym, 0] }
    source.insert("usergroups", **denies, gid: 7, title: "Banned group", description: "", disporder: 0, isbannedgroup: 1)
  end
  source_ids = native_accounts(source, engine)
  groups = BoardMove::NativeAccessTarget.new(source, engine)
  [access_group, access_member(1), direct_ban(2, now - 60, 0)].each { |row| groups.add(row) }
  source.require_transactional!(groups.tables)
  groups.apply!(members: source_ids, forums: {}, issues: [])
  native_group = source.query("SELECT #{group_id} FROM {prefix}#{group_table} WHERE #{group_name}='Imported 10: Officers'").rows.dig(0, 0)
  if php
    source.insert("acl_groups", group_id: native_group, forum_id: 9, auth_option_id: 27, auth_setting: -1)
    source.insert("user_group", group_id: native_group, user_id: 999, group_leader: 1, user_pending: 1)
    source.insert("banlist", ban_userid: source_ids.fetch(1), ban_start: now - 60, ban_end: now - 1, ban_reason: "Expired")
  elsif smf
    source.insert("board_permissions", id_group: native_group, id_profile: 5, permission: "post_reply_any", add_deny: 0)
    id = source.insert("ban_groups", name: "Expired", ban_time: now - 60, expire_time: now - 1,
      cannot_login: 1, reason: "Expired", notes: "")
    source.insert("ban_items", id_ban_group: id, id_member: source_ids.fetch(1))
  else
    source.update("usergroups", "gid", native_group, canview: 1, cancp: 1)
    source.insert("forumpermissions", fid: 9, gid: native_group, canview: 0, canviewthreads: 0)
    source.insert("banned", uid: source_ids.fetch(1), gid: 7, oldgroup: 2, oldadditionalgroups: "", olddisplaygroup: 0,
      admin: 0, dateline: now - 60, lifted: now - 1, reason: "Expired")
  end
end
rows = capture(source, engine)
raise "No group data" unless rows.any? { |row| row["type"] == "access_group" }
raise "No raw deny evidence" unless rows.any? { |row| row["type"] == "access_rule" && row["table"] == acl_table }
active = rows.select { |row| BoardMove::AccessRecord.active_global_ban?(row) }.map { |row| row["member"] }
raise "Native active restriction was lost or expired one applied" unless active == [source_ids.fetch(2)]

target_ids = nil
local_group_count = nil
target.snapshot(write: true, commit: true) do
  if !php && !smf
    denies = BoardMove::NativeBanPlan::MYBB_DENIES.to_h { |flag| [flag.to_sym, 0] }
    target.insert("usergroups", **denies, gid: 7, title: "Native banned group", description: "", disporder: 0, isbannedgroup: 1)
  end
  target_ids = native_accounts(target, engine)
  local_group_count = target.query("SELECT COUNT(*) FROM {prefix}#{group_table}").rows.dig(0, 0)
end
members = source_ids.invert.transform_values { |old| target_ids.fetch(old) }
issues = []
2.times do |i|
  migration = BoardMove::NativeAccessTarget.new(target, engine)
  rows.each { |row| migration.add(row) }
  target.require_transactional!(migration.tables)
  target.snapshot(write: true, commit: i == 1) do
    migration.apply!(members: members, forums: {}, issues: issues)
  end
  if i.zero?
    raise "Access rehearsal left groups" unless target.query("SELECT COUNT(*) FROM {prefix}#{group_table}").rows.dig(0, 0) == local_group_count
  end
end
raise "Source grant was copied into active ACLs" unless target.query("SELECT COUNT(*) FROM {prefix}#{acl_table}").rows.dig(0, 0).zero?
returned = capture(target, engine)
active = returned.select { |row| BoardMove::AccessRecord.active_global_ban?(row) }.map { |row| row["member"] }
raise "Direct mapped ban lost or ordinary account accidentally banned" unless active == [target_ids.fetch(2)]
raise "Membership missing" unless returned.any? { |row| row["type"] == "access_member" && row["active"] && row["member"] == target_ids.fetch(1) }
unprivileged = returned.select { |row| row["type"] == "access_group" && row["name"].include?("Officers") }
raise "Group missing" unless unprivileged.one?
if !php && !smf
  raise "Privileged group rights leaked" unless unprivileged.first.fetch("data").values_at("canview", "cancp", "issupermod") == [0, 0, 0]
end
raise "Missing review exclusions" unless issues.any? { |issue| issue["kind"] == "access_rule" }
puts "#{engine}: imported groups/memberships, raw denies and bans preserved; transaction rollback and fail-closed destination verified"
connection.close
