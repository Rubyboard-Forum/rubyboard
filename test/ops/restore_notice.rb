#!/usr/bin/env ruby
# Real MySQL/MariaDB restore rehearsal on a newly created socket-only synthetic
# schema. Uses just the existing stock phpBB config table definitions. Does not
# connect to an application or write the template database.
require "json"
require "digest"
require "set"
require "trilogy"
require "securerandom"
root = File.realpath(ENV.fetch("APPDIR", File.expand_path("../..", __dir__)))
require File.join(root, "lib/board_transfer")
require File.join(root, "lib/board_transfer/database")
require File.join(root, "lib/board_move")
require File.join(root, "lib/board_move/native_history")
require File.join(root, "lib/board_move/native_notice")

abort "Use a private disposable native lab" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
options = { socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"), encoding: "utf8mb4",
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]) }
admin = Trilogy.new(**options, database: ENV.fetch("DB_NAME", "rb_lab"))
abort "Use a socket-only server" unless admin.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_notice39_#{SecureRandom.hex(6)}"
admin.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci")
connection = Trilogy.new(**options, database: schema)

class NoticePackage
  attr_reader :rows, :history_key
  def initialize(rows = [], key:)
    @rows, @history_key = rows, key
  end
  def each(&block) = @rows.each(&block)
  def add(kind, **row) = @rows << row.merge("type" => kind)
  def add_history(*) = raise("Unexpected unrelated history")
end

class ChangingNoticePackage < NoticePackage
  def each(&block)
    @readings = (@readings || 0) + 1
    rows = if @readings == 1
      @rows
    else
      @rows.map { |r| r.merge("fields" => r.fetch("fields").merge("text" => "Different synthetic notice")) }
    end
    rows.each(&block)
  end
end

def check(value, error)
  raise error unless value
end

def rejected(message)
  yield
  raise "Expected rejected contact notice restoration"
rescue BoardMove::Invalid => error
  raise "Wrong restore rejection: #{error.message}" unless error.message.include?(message)
end

cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
issue = ->(*) {}
number = 0
blank = { "contact_admin_info" => "", "contact_admin_info_uid" => "", "contact_admin_info_bitfield" => "", "contact_admin_info_flags" => "7" }
make_db = lambda do |engine, enabled: "0", charset: nil|
  number += 1
  prefix = "notice#{number}_"
  db = BoardTransfer::Database.new(connection, prefix)
  %w[config config_text].each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE phpbb_mail_lab_root.phpbb_#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  if charset == "utf8mb4"
    db.query("ALTER TABLE {prefix}config_text MODIFY config_name VARCHAR(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci NOT NULL, MODIFY config_value MEDIUMTEXT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci NOT NULL")
  end
  db.query("CREATE TABLE {prefix}users (user_id INT PRIMARY KEY) ENGINE=InnoDB")
  { "version" => "3.#{engine[-1]}.1", "contact_admin_form_enable" => enabled, "unrelated_config" => "left alone" }.each do |key, value|
    db.insert("config", config_name: key, config_value: value, is_dynamic: 0)
  end
  blank.merge("unrelated_text" => "left alone").each do |key, value|
    db.insert("config_text", config_name: key, config_value: value)
  end
  db = BoardTransfer::Database.new(connection, prefix)
  BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
  [BoardTransfer::Database.new(connection, prefix), prefix]
end
record = lambda do |engine, text|
  { "type" => "notice_record", "catalog" => "a" * 32, "engine" => engine, "kind" => "notice", "id" => 1,
    "fields" => { "text" => text, "uid" => "a1234567", "bitfield" => "QA==", "flags" => "5", "enabled" => 1 } }
end
native = ->(db) { db.query("SELECT config_name,config_value FROM {prefix}config_text ORDER BY config_name").rows.to_h }
policy = ->(db) { db.query("SELECT config_name,config_value FROM {prefix}config ORDER BY config_name").rows.to_h }
write = lambda do |db, engine, rows, commit, restore: true, catalog: ("a" * 32), package: nil, &during|
  ENV["RESTORE_NOTICES"] = restore ? "yes" : "no"
  ENV["NOTICE_CATALOG"] = catalog
  package ||= NoticePackage.new(rows, key: cipher)
  db.snapshot(write: true, commit: commit) do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    adapter = BoardMove::NativeNotice.new(db, engine, issue: issue)
    adapter.apply(package, history: history)
    during&.call
    history.finish
    [adapter.approval_input, adapter.restoration]
  end
end
read = lambda do |db, engine, preserve|
  ENV["PRESERVE_NOTICES"] = preserve ? "yes" : "no"
  package = NoticePackage.new(key: cipher)
  db.snapshot do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.export(members: Set.new, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
    BoardMove::NativeNotice.new(db, engine, issue: issue).export(package, history: history)
  end
  package.rows
end

begin
  %w[phpbb31 phpbb32 phpbb33].each do |engine|
    db, _ = make_db.call(engine)
    original = engine == "phpbb31" ? "[b:a1234567]Café[/b:a1234567] &amp;" : "<t>Café &amp; &lt;literal&gt;</t>"
    row = record.call(engine, original)
    before, prior_policy = native.call(db), policy.call(db)
    archived = write.call(db, engine, [row], true, restore: false)
    check(archived.last.nil? && native.call(db) == before && read.call(db, engine, false) == [row], "Default contact import was active")
    trial = write.call(db, engine, [row], false)
    check(trial.last == { catalog: "a" * 32, inserted: 1, matched: 0, conflicts: 0, skipped: 0 }, "Wrong write review")
    check(native.call(db) == before && policy.call(db) == prior_policy, "Trial left contact settings")
    committed = write.call(db, engine, [row], true)
    check(committed == trial, "Approval changed between matching trial and commit")
    expected = before.merge("contact_admin_info" => original, "contact_admin_info_uid" => "a1234567",
      "contact_admin_info_bitfield" => "QA==", "contact_admin_info_flags" => "5")
    check(native.call(db) == expected && policy.call(db) == prior_policy, "Exact notice or disabled flag changed")
    no_op = write.call(db, engine, [row], true)
    check(no_op.last == { catalog: "a" * 32, inserted: 0, matched: 1, conflicts: 0, skipped: 0 } && native.call(db) == expected, "Identical tuple was rewritten")
    check(read.call(db, engine, false) == [row], "Source enabled metadata was changed")
    puts "#{engine}: archive-only, trial, exact disabled restore, identical no-op passed"
  end

  row = record.call("phpbb33", "<t>Private fixture</t>")
  cases = {
    "form before" => ["UPDATE {prefix}config SET config_value='1' WHERE config_name='contact_admin_form_enable'", "Disable"],
    "wrong native version" => ["UPDATE {prefix}config SET config_value='3.2.11' WHERE config_name='version'", "version"],
    "unknown form" => ["DELETE FROM {prefix}config WHERE config_name='contact_admin_form_enable'", "missing or ambiguous"],
    "modified text" => ["UPDATE {prefix}config_text SET config_value='Other notice' WHERE config_name='contact_admin_info'", "differs"],
    "modified blank flags" => ["UPDATE {prefix}config_text SET config_value='0' WHERE config_name='contact_admin_info_flags'", "differs"],
    "missing tuple" => ["DELETE FROM {prefix}config_text WHERE config_name='contact_admin_info_uid'", "missing, ambiguous"],
    "unexpected schema" => ["ALTER TABLE {prefix}config_text ADD COLUMN unexpected INT NOT NULL DEFAULT 0", "schema"],
    "nontransactional config" => ["ALTER TABLE {prefix}config ENGINE=MyISAM", "InnoDB"]
  }
  cases.each_value do |sql, reason|
    db, _ = make_db.call("phpbb33")
    db.query(sql)
    before, prior = native.call(db), policy.call(db)
    rejected(reason) { write.call(db, "phpbb33", [row], true) }
    check(native.call(db) == before && policy.call(db) == prior && read.call(db, "phpbb33", false).empty?, "Rejected write changed native or protected data")
  end
  db, _ = make_db.call("phpbb33", charset: "utf8mb4")
  db.query("UPDATE {prefix}config_text SET config_name='Contact_admin_info' WHERE config_name='contact_admin_info'")
  rejected("missing, ambiguous") { write.call(db, "phpbb33", [row], true) }
  db, _ = make_db.call("phpbb33")
  rejected("another phpBB version") { write.call(db, "phpbb33", [record.call("phpbb32", "<t>Text</t>")], true) }
  rejected("Choose NOTICE_CATALOG") { write.call(db, "phpbb33", [row], true, catalog: nil) }
  rejected("catalog is missing") { write.call(db, "phpbb33", [row], true, catalog: "f" * 32) }
  rejected("character set") { write.call(db, "phpbb33", [record.call("phpbb33", "<t>😀</t>")], true) }
  db, _ = make_db.call("phpbb33", charset: "utf8mb4")
  emoji = record.call("phpbb33", "<t>😀</t>")
  write.call(db, "phpbb33", [emoji], true)
  check(native.call(db)["contact_admin_info"] == "<t>😀</t>", "UTF8MB4 notice lost emoji")

  db, _ = make_db.call("phpbb33")
  trial = write.call(db, "phpbb33", [row], false)
  %w[text uid bitfield flags].zip(%w[contact_admin_info contact_admin_info_uid contact_admin_info_bitfield contact_admin_info_flags]).each do |value, key|
    text = row.dig("fields", value)
    db.query("UPDATE {prefix}config_text SET config_value=CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) WHERE config_name='#{key}'")
  end
  fresh = write.call(db, "phpbb33", [row], false)
  check(fresh.first != trial.first && fresh.last[:matched] == 1, "Preexisting tuple did not change approval")

  db, prefix = make_db.call("phpbb33")
  before = native.call(db)
  blocked = false
  write.call(db, "phpbb33", [row], false) do
    rival = Trilogy.new(**options, database: schema)
    begin
      rival.query("SET SESSION innodb_lock_wait_timeout=1")
      rival.query("UPDATE #{prefix}config SET config_value='1' WHERE config_name='contact_admin_form_enable'")
    rescue StandardError => error
      raise unless error.message.include?("Lock wait timeout")
      blocked = true
    ensure
      rival.close
    end
  end
  check(blocked && policy.call(db)["contact_admin_form_enable"] == "0" && native.call(db) == before, "Concurrent policy change was not locked")
  db.query("CREATE TRIGGER {prefix}tamper BEFORE UPDATE ON {prefix}config_text FOR EACH ROW SET NEW.config_value=IF(NEW.config_name='contact_admin_info',CONCAT(NEW.config_value,'!'),NEW.config_value)")
  rejected("did not survive exact") { write.call(db, "phpbb33", [row], true) }
  check(native.call(db) == before && read.call(db, "phpbb33", false).empty?, "Readback rejection did not roll back")
  db.query("DROP TRIGGER {prefix}tamper")
  rejected("changed during archive review") { write.call(db, "phpbb33", [row], true, package: ChangingNoticePackage.new([row], key: cipher)) }
  check(native.call(db) == before && read.call(db, "phpbb33", false).empty?, "Changed selected capture leaked through")
  puts "Wrong version/catalog/type/charset, enabled or modified tuple, lock, stale approval, changed archive and readback rollback passed."

  # Real max MEDIUMTEXT authored in the stock source. Digest the complete text
  # through native extraction, archive, rollback and one exact active write.
  source, _ = make_db.call("phpbb33", enabled: "1")
  max = BoardMove::NoticeRecord::MAX_BYTES
  source.query("UPDATE {prefix}config_text SET config_value=CONCAT(REPEAT('x',131070),CONVERT(X'E6BCA2' USING utf8mb4),REPEAT('z',#{max - 131_073})) WHERE config_name='contact_admin_info'")
  digest_query = "SELECT OCTET_LENGTH(config_value),LOWER(SHA2(CAST(config_value AS BINARY),256)) FROM {prefix}config_text WHERE config_name='contact_admin_info'"
  expected = source.query(digest_query).rows
  check(expected.first.first == max, "Synthetic source cannot store full MEDIUMTEXT")
  maximum = read.call(source, "phpbb33", true)
  parent = maximum.find { |r| r["kind"] == "notice" }
  catalog = parent.fetch("catalog")
  check(maximum.size == 130 && parent.dig("fields", "enabled") == 1 && parent.dig("fields", "bytes") == max, "Maximum source lost parts or metadata")
  destination, _ = make_db.call("phpbb33")
  before = destination.query(digest_query).rows
  trial = write.call(destination, "phpbb33", maximum.reverse, false, catalog: catalog)
  check(destination.query(digest_query).rows == before && read.call(destination, "phpbb33", false).empty?, "Maximum trial left native/protected records")
  committed = write.call(destination, "phpbb33", maximum.reverse, true, catalog: catalog)
  check(committed == trial && destination.query(digest_query).rows == expected && policy.call(destination)["contact_admin_form_enable"] == "0", "Maximum restoration changed bytes or enabled the form")
  returned = read.call(destination, "phpbb33", false)
  order = ->(r) { r.values_at("kind", "id") }
  check(returned.sort_by(&order) == maximum.sort_by(&order), "Maximum protected original changed")
  puts "Full #{max}-byte notice / #{maximum.size - 1} UTF-8 parts: exact real capture, disabled restore, rollback and protected return passed."
ensure
  connection.close
  admin.query("DROP DATABASE #{schema}")
  admin.close
end
