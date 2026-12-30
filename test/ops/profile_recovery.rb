#!/usr/bin/env ruby
# Clone the profile tables and four synthetic users from a completed
# profile-enabled forum_move fixture. All test writes roll back, and the
# scratch prefix is removed. Never point at a real forum.
# DISPOSABLE_TEST=yes PREFIX=rb_profile_recovery_ PROFILE_TEMPLATE_PREFIX=qa180smf_ \
#   ruby test/ops/profile_recovery.rb smf21
require "trilogy"
require "set"
require "json"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/profile_record"
require_relative "../../lib/board_move/native_history"

abort "Choose a disposable synthetic profile schema" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "PROFILE_TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct nonoverlapping prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Dedicated test prefix must be empty" unless db.table_names.empty?

class RecoveryRows
  attr_reader :result
  def initialize = @result = []
  def add(kind, **row) = @result << row.transform_keys(&:to_s).merge("type" => kind)
end

def check(value, error)
  raise error unless value
end

smf = engine.start_with?("smf")
mybb = engine == "mybb18"
user_table, id_col, name_col, stamp_col, profile_key, defined, def_key, def_name, guard_tables = if smf
  ["members", "id_member", "member_name", "date_registered", "cust_cclub", "custom_fields", "id_field", "field_name", %w[custom_fields themes settings]]
elsif mybb
  ["users", "uid", "username", "regdate", "fid45", "profilefields", "fid", "name", %w[profilefields userfields datacache]]
else
  ["users", "user_id", "username", "user_regdate", "clubcode", "profile_fields", "field_id", "field_name", %w[profile_fields profile_fields_data profile_lang profile_fields_lang lang]]
end
created = []
begin
  ([user_table] + guard_tables).each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    condition = case table
    when user_table then "WHERE #{name_col} IN ('Author','Host','Reader','Peer')"
    when "settings" then "WHERE variable='displayFields'"
    when "datacache" then "WHERE title='profilefields'"
    when "themes"
      "WHERE id_member IN (SELECT #{id_col} FROM {prefix}#{user_table}) AND variable='cust_cclub'"
    when "userfields"
      "WHERE ufid IN (SELECT #{id_col} FROM {prefix}#{user_table})"
    when "profile_fields_data"
      "WHERE user_id IN (SELECT #{id_col} FROM {prefix}#{user_table})"
    else ""
    end
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table} #{condition}")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  db.require_transactional!([user_table] + guard_tables)
  key = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
  BoardMove::NativeHistoryStore.new(db, engine, key).prepare!
  created << BoardMove::NativeHistoryStore::TABLE
  db = BoardTransfer::Database.new(connection, prefix)
  ids = db.query("SELECT #{name_col},#{id_col} FROM {prefix}#{user_table}").rows.to_h
  source, host, reader, peer = %w[Author Host Reader Peer].map { |name| ids.fetch(name) }
  members = ids.values.to_set
  accounts = Struct.new(:ids) { def guest?(row) = row.fetch("author") == 99 }.new({ 17 => host, 18 => reader, 19 => peer, 99 => peer })
  raw_table = smf ? "themes" : mybb ? "userfields" : "profile_fields_data"
  initial = db.query("SELECT * FROM {prefix}#{raw_table}").rows
  initial_member = db.query("SELECT #{id_col},#{stamp_col},#{name_col} FROM {prefix}#{user_table} ORDER BY #{id_col}").rows
  issues = []
  report = ->(*args) { issues << args }

  db.snapshot(write: true, commit: false) do
    package = Struct.new(:history_key).new(key)
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    first = RecoveryRows.new
    BoardMove::ProfileRecord.read(db, engine, first, members: members, issue: report)
    live = first.result.find { |row| row["field"] == profile_key && row["member"] == source }
    check(live && live["value"] == "Club 2026", "Missing synthetic profile source")
    source_fields = live.except("type")
    writer = BoardMove::ProfileRecord::Writer.new(db, engine, issue: report, restore: "yes")
    writer.apply(source_fields.merge("member" => 17), accounts, history: history)
    rejected = source_fields.merge("member" => 18, "value" => "Historical unmatched", "personal" => true, "fingerprint" => "a" * 64)
    writer.apply(rejected, accounts, history: history)
    cross = rejected.merge("engine" => smf ? "mybb18" : "smf21", "value" => "Cross-family evidence")
    writer.apply(cross, accounts, history: history)
    missing = rejected.merge("field" => "historical_missing", "value" => "Absent field evidence")
    writer.apply(missing, accounts, history: history)
    disabled = BoardMove::ProfileRecord::Writer.new(db, engine, issue: report, restore: "no")
    held = source_fields.merge("type" => "profile_archive", "member" => 19, "value" => "Unrestored private evidence", "personal" => true)
    disabled.apply(held, accounts, history: history)
    writer.apply(cross.merge("field" => "oversized", "value" => "\\" * (256 * 1024)), accounts, history: history)
    check(issues.any? { |args| args.last.include?("exceeds the protected archive limit") }, "Oversized archive omitted without review")
    begin
      writer.apply(rejected.merge("member" => 99), accounts, history: history)
      raise "Guest archive accepted"
    rescue BoardMove::Invalid
    end
    history.finish

    saved = lambda do
      Enumerator.new do |out|
        BoardMove::NativeHistoryStore.new(db, engine, key).read do |row|
          check(row.fetch("kind") == "profile_archive", "Unexpected native history record")
          out << row
        end
      end
    end
    records = saved.call.to_a
    check(records.size == 4, "Successfully restored or oversized field stored in the protected history, or omitted archive")
    check(records.all? { |row| JSON.parse(row.dig("data", "original"))["personal"] }, "Original archive flags not retained for staff review")
    check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history WHERE entry LIKE '%Historical unmatched%' OR entry LIKE '%Cross-family evidence%'").rows == [[0]], "Private evidence written in clear text")
    report_read = lambda do |included = members|
      output, warnings = RecoveryRows.new, []
      BoardMove::ProfileRecord.read(db, engine, output, members: included, issue: ->(*args) { warnings << args }, saved: saved.call)
      [output.result, warnings]
    end
    expected = [rejected.merge("member" => reader), cross.merge("member" => reader), missing.merge("member" => reader), held.merge("member" => peer)].map do |row|
      row.merge("type" => "profile_archive", "personal" => false)
    end.sort_by { |row| [row["member"], row["engine"], row["field"]] }
    archives = ->(rows) { rows.select { |row| row["type"] == "profile_archive" }.sort_by { |row| [row["member"], row["engine"], row["field"]] } }
    rows, _warnings = report_read.call
    check(archives.call(rows) == expected, "Unrestored field return changed or gained personal access")
    check(rows.any? { |row| row["type"] == "profile" && row["member"] == host && row["field"] == profile_key && row["value"] == "Club 2026" }, "Successfully restored field did not rely on native state")
    check(!records.any? { |row| row["member"] == host }, "Successfully restored profile was duplicated in protected history")

    scenario = lambda do |&block|
      db.query("SAVEPOINT profile_recovery_change")
      begin
        block.call
      ensure
        db.query("ROLLBACK TO SAVEPOINT profile_recovery_change")
        db.query("RELEASE SAVEPOINT profile_recovery_change")
      end
      check(archives.call(report_read.call.first) == expected, "Native archive rollback changed unaffected records")
    end
    scenario.call do
      result = db.update(defined, def_key, 45, def_name => "Changed native definition")
      check(result.affected_rows == 1, "Expected one native definition edit")
      returned, warnings = report_read.call
      still = expected.reject { |row| row["engine"] == engine && row["field"] == profile_key }
      check(archives.call(returned) == still, "Changed native definition restored stale protected values or dropped unrelated entries")
      check(warnings.count { |_, _, reason| reason.include?("field changed") } == 2, "Changed native definition omissions not reviewed")
    end
    scenario.call do
      result = db.update(user_table, id_col, reader, stamp_col => 2)
      check(result.affected_rows == 1, "Expected owner identity change")
      returned, warnings = report_read.call
      check(archives.call(returned) == expected.reject { |row| row["member"] == reader }, "Reused native owner inherited protected values")
      check(warnings.count { |_, _, reason| reason.include?("owner changed") } == 3, "Changed owner omissions not reviewed")
    end
    scenario.call do
      replacement = source_fields.merge("value" => "Owner edited")
      check(BoardMove::ProfileRecord.adapter(db, engine).write(replacement, member: reader, issue: report), "Native replacement fixture failed")
      returned, warnings = report_read.call
      check(archives.call(returned) == expected.reject { |row| row["member"] == reader && row["engine"] == engine && row["field"] == profile_key }, "Native value did not take precedence")
      check(returned.any? { |row| row["type"] == "profile" && row["member"] == reader && row["value"] == "Owner edited" }, "Owner native edit lost")
      check(warnings.any? { |_, _, reason| reason.include?("field changed") }, "Native value conflict not reviewed")
    end
    returned, warnings = report_read.call(members - [reader])
    check(archives.call(returned) == expected.reject { |row| row["member"] == reader }, "Excluded owner inherited archived fields")
    check(warnings.count { |_, _, reason| reason.include?("owner excluded") } == 3, "Excluded owner omission not reviewed")
    check((issues + warnings).none? { |_, _, reason| reason.match?(/Historical unmatched|Cross-family evidence|Unrestored private evidence|Owner edited/) }, "Review exposed private profile text")
  end
  check(db.query("SELECT * FROM {prefix}#{raw_table}").rows == initial, "Native rollback changed profile values")
  check(db.query("SELECT #{id_col},#{stamp_col},#{name_col} FROM {prefix}#{user_table} ORDER BY #{id_col}").rows == initial_member, "Native rollback changed owner identities")
  check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows == [[1]], "Native rollback left protected evidence")
  puts "#{engine}: live-only restored field, sealed disabled/mismatched/cross-family values, omitted oversize, owner and definition edits, physical conflicts, excluded owners and rollback passed"
ensure
  db.query("DROP TABLE #{created.map { |table| "{prefix}#{table}" }.join(',')}") if created.any?
  connection.close
end
