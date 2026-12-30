#!/usr/bin/env ruby
# Use a fresh rb_smf_rules41_* database on a local socket-only lab. Provide
# STOCK_SCHEMAS (directory of extracted 2.0/2.1 installer definitions) and
# STOCK_SMF218 path (the matching 2.1.8 installer table fixture).
# Only synthetic rows are inserted into the stock table shapes.
require "json"
require "set"
require "pathname"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/smf_inbox_rules"

abort "Choose a fresh synthetic inbox rule database" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Arb_smf_rules41_[a-z0-9_]{1,30}\z/.match?(ENV.fetch("DB_NAME")) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
abort "Expected a fresh database" unless connection.query("SHOW TABLES").rows.empty?
codec = BoardMove::SmfInboxRules

def check(value, error)
  raise error unless value
end

def reject
  yield
  raise "Expected rejected inbox rule"
rescue BoardMove::Invalid
  true
end

def table_ddl(path)
  source = File.read(path)
  source[/CREATE TABLE [a-z0-9_]+_pm_rules\s*\(.*?\) ENGINE=InnoDB DEFAULT CHARSET=utf8 COLLATE=utf8_general_ci;/m] ||
    raise("Expected the local stock SMF installer table definition")
end

def record(engine, name: "Private fixture <b> &amp; café")
  if engine == "smf20"
    # The migration reads these native PHP-style literals as text only.
    criteria = 'a:2:{i:0;a:2:{s:1:"t";s:3:"mid";s:1:"v";i:500;}i:1;a:2:{s:1:"t";s:3:"msg";s:1:"v";s:5:"café";}}'
    actions = 'a:1:{i:0;a:2:{s:1:"t";s:3:"lab";s:1:"v";i:0;}}'
  else
    criteria = %q{[ {"t":"mid","v":500},{"t":"msg","v":"café"} ]}
    actions = %q{[{"t":"lab","v":42}]}
  end
  { "rule_name" => name, "criteria" => criteria, "actions" => actions, "delete_pm" => 0, "is_or" => 1 }
end

# Strict field validation must reject extra/unknown keys and nonnative
# types, but allow raw payloads and storage-valid unusual scalar values.
%w[smf20 smf21].each do |engine|
  fields = record(engine)
  check(codec.validate!(fields, engine).equal?(fields), "Validation rewrote the original fields")
  check(codec.validate!(fields.merge("rule_name" => "🚀" * 60, "criteria" => "\0\n<private>", "actions" => "", "delete_pm" => 255, "is_or" => 2), engine), "Storage-valid uncommon evidence rejected")
  [fields.except("criteria"), fields.merge("owner" => 5), fields.transform_keys(&:to_sym), fields.merge("rule_name" => "é" * 61),
    fields.merge("criteria" => "x" * 65_536), fields.merge("actions" => "雨" * 21_846), fields.merge("actions" => "\xff".b.force_encoding(Encoding::UTF_8)),
    fields.merge("rule_name" => "é".encode(Encoding::ISO_8859_1)), fields.merge("criteria" => []), fields.merge("actions" => nil),
    fields.merge("delete_pm" => 256), fields.merge("is_or" => -1), fields.merge("is_or" => true), fields.merge("delete_pm" => 1.0)].each do |invalid|
    reject { codec.validate!(invalid, engine) }
  end
  reject { codec.validate!(fields, "mybb18") }
end

root = Pathname.new(ENV.fetch("STOCK_SCHEMAS")).realpath
versions = %w[2.0.2 2.0.7 2.0.15 2.0.17 2.0.18 2.0.19 2.1.0 2.1.1 2.1.2 2.1.3 2.1.4 2.1.5 2.1.6 2.1.7 2.1.8]
paths = versions.map { |version| version == "2.1.8" ? Pathname.new(ENV.fetch("STOCK_SMF218")).realpath : root.join("schema-#{version}.sql") }
issues = []
callback = ->(*row) { issues << row }
begin
  versions.zip(paths).each_with_index do |(version, path), index|
    engine = version.start_with?("2.0.") ? "smf20" : "smf21"
    prefix = "stock#{index}_"
    db = BoardTransfer::Database.new(connection, prefix)
    check(db.table_names.empty?, "Scratch prefix already used")
    db.query(table_ddl(path).sub(/\ACREATE TABLE [a-z0-9_]+_pm_rules/, "CREATE TABLE {prefix}pm_rules"))
    db = BoardTransfer::Database.new(connection, prefix)
    db.query("SET SESSION sql_mode=CONCAT(@@sql_mode, ',NO_AUTO_VALUE_ON_ZERO')")
    expected = []
    insert = lambda do |id, owner, fields, included: true|
      db.insert("pm_rules", id_rule: id, id_member: owner, **fields)
      expected << { "member" => owner, "origin_id" => id, "fields" => fields } if included
    end
    fields = record(engine)
    insert.call(1, 10, fields)
    insert.call(2, 12, fields.merge("delete_pm" => 1, "actions" => engine == "smf20" ? "a:0:{}" : "[]"))
    insert.call(3, 10, fields.merge("rule_name" => "é" * 60, "criteria" => "\0" + "雨" * 21_844 + "xy", "actions" => "x" * 65_533 + "\0\n", "delete_pm" => 255, "is_or" => 2))
    insert.call(4, 12, fields.merge("rule_name" => "", "criteria" => "", "actions" => ""))
    insert.call(5, 999, fields.merge("rule_name" => "Excluded private owner", "delete_pm" => 255), included: false)
    insert.call(0, 10, fields, included: false)
    insert.call(6, 0, fields.merge("rule_name" => "Orphan zero owner"), included: false)
    # Cross multiple row and owner pages, retain repeated definitions under
    # separate native rule IDs and do not collapse owners with the same rule.
    57.times { |offset| insert.call(100 + offset, 10, fields) }
    [1000, 1250, 1500].each_with_index { |owner, offset| insert.call(300 + offset, owner, fields.merge("rule_name" => "Batched owner")) }
    max_owner = engine == "smf20" ? 2**32 - 1 : 2**24 - 1
    insert.call(2**32 - 1, max_owner, fields.merge("rule_name" => "Native width boundary"))
    members = Set[10, 12, max_owner, *(1000..1500).to_a.reverse]
    query = "SELECT id_member,id_rule,SHA2(rule_name,256),SHA2(criteria,256),SHA2(actions,256),delete_pm,is_or FROM {prefix}pm_rules ORDER BY id_member,id_rule"
    before = db.query(query).rows
    issues.clear
    rows = db.snapshot { codec.new(db, engine, issue: callback).each(members: members).to_a }
    check(rows == expected.sort_by { |row| row.values_at("member", "origin_id") }, "Native rule content/owner/cursor changed in #{version}")
    check(rows.find { |row| row["origin_id"] == 3 }["fields"].values_at("criteria", "actions").map(&:bytesize) == [65_535, 65_535], "Native TEXT capacity changed")
    check(issues.map { |kind, id, _| [kind, id] }.sort == [0, 3, 4].map { |id| ["inbox_record", id] }, "Invalid or unrelated owner warnings")
    check(issues.none? { |_, _, reason| reason.include?("Private fixture") || reason.include?("Excluded private owner") }, "Private rule text leaked in a warning")
    check(db.query(query).rows == before, "Reader modified native rules")
    issues.clear
    check(codec.new(db, engine, issue: callback).each(members: Set.new).to_a.empty? && issues.empty?, "Empty selection read private rule data")
    reject { codec.new(db, engine, issue: callback).each(members: Set[0]).to_a }
    reject { codec.new(db, engine, issue: callback).each(members: Set[max_owner + 1]).to_a }
    puts "SMF #{version}: #{rows.size} exact rules, owner/rule/page bounds, raw UTF-8/controls and full TEXT byte widths, excluded owner privacy and read-only capture passed"
  end

  # Optional absent/reduced/custom tables must never return partial rule
  # definitions. Reject unsafe/nonstock layouts without selecting text.
  empty = BoardTransfer::Database.new(connection, "absent_")
  issues.clear
  check(codec.new(empty, "smf21", issue: callback).each(members: Set[1]).to_a.empty? && issues.empty?, "Absent native rule table should be inert")
  ["DROP COLUMN actions", "ADD COLUMN extension_text TEXT", "MODIFY is_or TINYINT NOT NULL", "MODIFY id_member INT UNSIGNED NOT NULL", "CONVERT TO CHARACTER SET latin1 COLLATE latin1_swedish_ci"].each_with_index do |change, i|
    prefix = "malformed#{i}_"
    db = BoardTransfer::Database.new(connection, prefix)
    db.query("CREATE TABLE {prefix}pm_rules LIKE stock14_pm_rules")
    db.query("ALTER TABLE {prefix}pm_rules #{change}")
    db = BoardTransfer::Database.new(connection, prefix)
    issues.clear
    check(codec.new(db, "smf21", issue: callback).each(members: Set[1]).to_a.empty? && issues.size == 1 && issues.first.take(2) == ["inbox_record", 0], "Incomplete/incompatible schema returned fields")
  end
  db = BoardTransfer::Database.new(connection, "unicode4_")
  db.query("CREATE TABLE {prefix}pm_rules LIKE stock14_pm_rules")
  db.query("ALTER TABLE {prefix}pm_rules MODIFY rule_name VARCHAR(60) CHARACTER SET utf8mb4 NOT NULL, MODIFY criteria TEXT CHARACTER SET utf8mb4 NOT NULL, MODIFY actions TEXT CHARACTER SET utf8mb4 NOT NULL")
  db = BoardTransfer::Database.new(connection, "unicode4_")
  raw = record("smf21", name: "🚀" * 60).merge("criteria" => "x" * 65_531 + "🚀", "actions" => "\0\n")
  db.insert("pm_rules", id_rule: 1, id_member: 1, **raw)
  check(db.snapshot { codec.new(db, "smf21", issue: callback).each(members: Set[1]).to_a } == [{ "member" => 1, "origin_id" => 1, "fields" => raw }], "Four-byte UTF-8 stock-width table altered raw fields")
  puts "Strict native field validation, absent and five unsupported layouts, UTF-8 four-byte stock-width columns passed"
ensure
  connection.close
end
