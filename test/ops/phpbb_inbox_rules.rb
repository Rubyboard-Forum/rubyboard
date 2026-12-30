#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes PHPBB_RELEASES=/path/to/releases ruby test/ops/phpbb_inbox_rules.rb
# PHPBB_RELEASES contains 3.0.14/phpBB3, 3.1.12/phpBB3, 3.2.11/phpBB3 and phpBB3 (3.3).
# Uses local installer declarations only and creates its own temporary database.
require "securerandom"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_inbox_rules"

def check(value, error)
  raise error unless value
end

def reject
  yield
  raise "Expected invalid inbox record"
rescue BoardMove::Invalid
end

# Reproduce the MySQL 4.1 installer schema. Later releases use migrations.
# Check the declaration and the 3.2 user ID change against each release.
def installer_sql(root, engine, directory)
  first = root.join("3.0.14/phpBB3/install/schemas/mysql_41_schema.sql").read
  sql = first[/CREATE TABLE phpbb_privmsgs_rules \(.*?\) CHARACTER SET .*?;/m]
  check(sql && first.include?("user_message_rules tinyint(1) UNSIGNED"), "Unexpected phpBB 3.0 DDL")
  unless engine == "phpbb30"
    data = root.join(directory, "phpbb/db/migration/data")
    base = data.join("v30x/release_3_0_0.php").read
    section = base[/'privmsgs_rules'\s*=>\s*array\((.*?)'PRIMARY_KEY'\s*=>\s*'rule_id'/m, 1]
    expected = %w[rule_id user_id rule_check rule_connection rule_string rule_user_id rule_group_id rule_action rule_folder_id]
      .zip(%w[UINT UINT UINT UINT VCHAR_UNI UINT UINT UINT INT:11])
    check(section && section.scan(/'(\w+)'\s*=>\s*array\('([\w:]+)'/) == expected &&
      base.match?(/'user_message_rules'\s*=>\s*array\('BOOL'/), "Unexpected phpBB migration")
    if engine != "phpbb31"
      migration = data.join("v320/default_data_type_ids.php").read
      changes = migration[/'privmsgs_rules'\s*=>\s*array\((.*?)'privmsgs_to'/m, 1]
      check(changes.scan(/'(\w+)'\s*=>\s*array\('ULINT'/).flatten.sort == %w[rule_user_id user_id], "Unexpected phpBB account ID changes")
      sql = sql.gsub(/(user_id|rule_user_id) mediumint\(8\)/, '\1 int(10)')
    end
  end
  sql.sub("phpbb_privmsgs_rules", "{prefix}privmsgs_rules").sub(") CHARACTER SET", ") ENGINE=InnoDB CHARACTER SET")
end

class RuleDatabase < BoardTransfer::Database
  attr_reader :pages

  def query(sql)
    result = super
    if sql.include?("r.rule_string")
      raise "Fetched private text for excluded owner" if result.rows.any? { |row| row[1] == 99 }
      raise "Unbounded private text query" if result.rows.size > 250
      @pages = @pages.to_i + 1
    end
    result
  end
end

abort "A disposable socket-only lab is required" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
root = Pathname.new(ENV.fetch("PHPBB_RELEASES")).realpath
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
check(conn.query("SELECT @@skip_networking").rows == [[1]], "Socket-only lab required")
schema = "rb_inbox41_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  profiles = { "phpbb30" => "3.0.14/phpBB3", "phpbb31" => "3.1.12/phpBB3", "phpbb32" => "3.2.11/phpBB3", "phpbb33" => "phpBB3" }
  profiles.each do |engine, directory|
    klass = BoardMove::PhpbbInboxRules
    issues = []
    issue = ->(*values) { issues << values }
    prefix = "#{engine}_"
    db = RuleDatabase.new(conn, prefix)
    check(klass.new(db, engine, issue: issue).each(members: Set[10]).to_a.empty? && issues.empty?, "Absent table was captured")
    db.query(installer_sql(root, engine, directory))
    wide = %w[phpbb32 phpbb33].include?(engine)
    max = wide ? 4_294_967_295 : 16_777_215
    db.query("CREATE TABLE {prefix}users (user_id #{wide ? 'int' : 'mediumint'} unsigned PRIMARY KEY, user_message_rules tinyint(1) unsigned NOT NULL DEFAULT 0) ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}users VALUES (10,1),(11,0),(99,1),(#{max},255)")
    db = RuleDatabase.new(conn, prefix)
    members = Set[10, 11, max]
    values = { "rule_check" => 1, "rule_connection" => 5, "rule_string" => "  Café &amp; paper  ",
      "rule_action" => 1, "rule_user_id" => 0, "rule_group_id" => 0, "rule_folder_id" => 27 }
    fields = values.merge("user_message_rules" => 1)
    check(klass.validate!(fields, engine).equal?(fields), "Validator normalized a rule")
    reject { klass.validate!(fields, "mybb18") }
    reject { klass.validate!(fields.except("user_message_rules"), engine) }
    reject { klass.validate!(fields.merge("opaque" => 1), engine) }
    reject { klass.validate!(fields.merge(rule_string: "other"), engine) }
    reject { klass.validate!(nil, engine) }
    { "rule_string" => ["x" * 256, nil, "\xff".b.force_encoding("UTF-8")],
      "rule_user_id" => [-1, max + 1, true, "3"], "rule_action" => [16_777_216, -1],
      "rule_check" => [nil, "2"], "rule_connection" => [false, 0.1],
      "rule_group_id" => [16_777_216, {}], "rule_folder_id" => [-2_147_483_649, 2_147_483_648],
      "user_message_rules" => [-1, 256, false] }.each do |key, invalid|
      invalid.each { |value| reject { klass.validate!(fields.merge(key => value), engine) } }
    end
    expected = []
    add = lambda do |id, user, flag, changes|
      native = values.merge(changes)
      db.insert("privmsgs_rules", native.merge("rule_id" => id, "user_id" => user))
      expected << { "member" => user, "origin_id" => id, "fields" => native.merge("user_message_rules" => flag) }
    end
    add.call(1, 10, 1, {})
    add.call(2, 11, 0, "rule_check" => 2, "rule_connection" => 9, "rule_action" => 4, "rule_user_id" => max,
      "rule_string" => "a:1:{s:4:\"test\";i:3;}", "rule_folder_id" => -1)
    add.call(3, 10, 1, "rule_check" => 2, "rule_connection" => 10, "rule_group_id" => 16_777_215, "rule_string" => "ë" * 255)
    add.call(4, 10, 1, "rule_string" => "<em>raw</em>\r\n", "rule_folder_id" => -2_147_483_648)
    db.insert("privmsgs_rules", values.merge("rule_id" => 5, "user_id" => 99, "rule_string" => "Excluded private word"))
    500.times { |index| add.call(index + 6, 11, 0, {}) }
    add.call(16_777_215, max, 255, "rule_string" => "", "rule_check" => 0, "rule_connection" => 13,
      "rule_action" => 16_777_215, "rule_folder_id" => 2_147_483_647)
    read = -> { db.snapshot { klass.new(db, engine, issue: issue).each(members: members).to_a } }
    check(read.call == expected && db.pages == 3, "Rule data changed or was not batched")
    check(issues.size == 1 && issues.first[0, 2] == ["inbox_record", 0] && issues.first.last.start_with?("1 "), "Missing exclusion count")
    db.query("ALTER TABLE {prefix}users DROP COLUMN user_message_rules")
    check(read.call == expected.map { |r| r.merge("fields" => r["fields"].merge("user_message_rules" => nil)) }, "Unknown flag fabricated")
    db.query("ALTER TABLE {prefix}privmsgs_rules DROP COLUMN rule_connection")
    check(read.call.empty? && issues.last.last.include?("schema"), "Partial schema accepted")
    check(!issues.to_s.match?(/private word|Café|<em>|test/), "Private rule in diagnostics")
    puts "#{engine}: #{expected.length} exact included rules, private text scoped, stale references inert, schema and limits passed"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
