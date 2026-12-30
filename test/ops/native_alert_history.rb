#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_fixture TEMPLATE_PREFIX=qa123 ruby test/ops/native_alert_history.rb
require "tmpdir"
require "trilogy"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/inventory"
%w[native_preferences native_access_source native_access_target native_accounts native_tree native_media native_source native_target].each do |part|
  require_relative "../../lib/board_move/#{part}"
end

def check(ok, message)
  raise message unless ok
end

def rejects(reason)
  yield
  raise "Expected alert history rejection"
rescue BoardMove::Invalid => error
  raise unless reason.match?(error.message)
end

# Only clone schema and installed group and permission catalogs into a new database.
def fixture(db, template, prefix, engine)
  names = db.query("SELECT table_name FROM information_schema.tables WHERE table_schema='#{template}' AND table_type='BASE TABLE'").rows.flatten
  names.grep(/\A#{prefix}/).each do |name|
    table = name.delete_prefix(prefix)
    next if table.start_with?("rubyboard_")
    check(/\A[a-zA-Z0-9_]+\z/.match?(table), "Unexpected schema name")
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{name}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  case engine
  when /phpbb/
    db.query("INSERT INTO {prefix}groups SELECT * FROM #{template}.#{prefix}groups WHERE group_name IN ('GUESTS','REGISTERED','ADMINISTRATORS')")
    db.query("INSERT INTO {prefix}acl_options SELECT * FROM #{template}.#{prefix}acl_options")
    db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
  when "mybb18"
    db.query("INSERT INTO {prefix}usergroups SELECT * FROM #{template}.#{prefix}usergroups WHERE gid<=7")
  end
  BoardMove::NativeHistoryStore.new(db, engine, BoardMove::HistoryCipher.load!).prepare!
end

# The minimal installer templates do not include delivered alerts. Use
# phpBB v310/notifications_schema_fix.php and SMF install_2-1_mysql.sql.
def alert_schema(db, engine)
  case engine
  when "phpbb31", "phpbb32", "phpbb33"
    db.query(<<~SQL)
      CREATE TABLE IF NOT EXISTS {prefix}notification_types (
        notification_type_id SMALLINT UNSIGNED PRIMARY KEY AUTO_INCREMENT,
        notification_type_name VARCHAR(255) NOT NULL UNIQUE,
        notification_type_enabled TINYINT UNSIGNED NOT NULL DEFAULT 1
      ) ENGINE=InnoDB
    SQL
    db.query(<<~SQL)
      CREATE TABLE IF NOT EXISTS {prefix}notifications (
        notification_id INT UNSIGNED PRIMARY KEY AUTO_INCREMENT,
        notification_type_id SMALLINT UNSIGNED NOT NULL, item_id MEDIUMINT UNSIGNED NOT NULL,
        item_parent_id MEDIUMINT UNSIGNED NOT NULL, user_id INT UNSIGNED NOT NULL,
        notification_read TINYINT UNSIGNED NOT NULL, notification_time INT UNSIGNED NOT NULL,
        notification_data TEXT NOT NULL, KEY (notification_type_id,item_id), KEY (user_id,notification_read)
      ) ENGINE=InnoDB
    SQL
    "notifications"
  when "smf21"
    db.query(<<~SQL)
      CREATE TABLE IF NOT EXISTS {prefix}user_alerts (
        id_alert INT UNSIGNED PRIMARY KEY AUTO_INCREMENT,
        alert_time INT UNSIGNED NOT NULL, id_member MEDIUMINT UNSIGNED NOT NULL,
        id_member_started MEDIUMINT UNSIGNED NOT NULL, member_name VARCHAR(255) NOT NULL,
        content_type VARCHAR(255) NOT NULL, content_id INT UNSIGNED NOT NULL, content_action VARCHAR(255) NOT NULL,
        is_read INT UNSIGNED NOT NULL, extra TEXT NOT NULL, KEY (id_member), KEY (alert_time)
      ) ENGINE=InnoDB
    SQL
    "user_alerts"
  end
end

def seed(db, table)
  if table == "notifications"
    db.insert("notification_types", notification_type_id: 2, notification_type_name: "notification.type.quote")
  end
  (1..130).map do |id|
    owner = id == 130 ? 999 : 77
    if table == "notifications"
      raw = { notification_id: id, notification_type_id: id == 129 ? 3 : 2, item_id: id + 2,
        item_parent_id: id + 3, user_id: owner, notification_read: id % 2, notification_time: 1_608_000_000 + id }
      db.insert(table, raw.merge(notification_data: "never-import"))
      raw[:notification_type_name] = "notification.type.quote" unless id == 129
    else
      raw = { id_alert: id, alert_time: 1_608_000_000 + id, id_member: owner,
        id_member_started: 98, member_name: "private-name-ñ", content_type: "msg",
        content_id: id + 10, content_action: "mention", is_read: id.even? ? 0 : 1_700_000_000,
        extra: id == 129 ? "x" * 65_535 : "private-link-<tag>\\n" }
      db.insert(table, raw)
    end
    raw.transform_keys(&:to_s)
  end.take(129)
end

def discussions(pkg, engine)
  BoardTransfer.new_file(pkg.discussions) do |file|
    writer = BoardTransfer::Writer.new(file, engine)
    writer.add("forum", id: 2, name: "Synthetic board")
    writer.add("topic", id: 3, title: "Test topic", pinned: false, locked: false)
    writer.add("post", id: 4, author: 1, name: "Reader", time: 1_600_000_000, body: "Synthetic text")
    writer.finish
  end
end

def history(dir)
  check(!File.read(File.join(dir, "records.jsonl")).match?(/never-import|private-name|private-link|notification\.type\.quote/), "Readable source data")
  rows = []
  BoardMove::Package.new(dir).each do |row|
    next unless row["type"] == "history"
    raise "Native marker exported" if row.dig("record", "kind") == "alert_owner"
    rows << row["record"] if row.dig("record", "kind") == "alert_history"
  end
  rows
end

def capture(root, db, engine, option)
  ENV["PRESERVE_ALERTS"] = option
  dir = Dir.mktmpdir("source", root)
  tables = nil
  BoardMove::Package.new(dir).write(engine) do |pkg|
    discussions(pkg, engine)
    tables = BoardMove::AlertHistory.new(db, engine).export(pkg, links: { "member" => Set[77] })
  end
  [tables, history(dir)]
end

def rubyboard_export(root, rows)
  dir = Dir.mktmpdir("to-native", root)
  BoardMove::Package.new(dir).write("rubyboard") do |pkg|
    discussions(pkg, "rubyboard")
    pkg.add("section", id: 1, name: "Fixture", position: 1)
    pkg.add("branch", id: 2, section: 1, parent: 0, position: 1, description: "", access: "staff")
    pkg.add("member", id: 1, name: "Reader", status: "active", time: 1_500_000_000)
    rows.each { |row| pkg.add_history(row.merge("member" => 1), preserved: true) }
  end
  dir
end

def reread(root, db, engine)
  destination = Dir.mktmpdir("from-native", root)
  BoardMove::NativeSource.new(db, engine).read(destination)
  history(destination)
end

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic templates on a local socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Networking must be disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_alert_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("alerts") do |root|
    key = File.join(root, "history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key
    earlier = nil
    profiles.sort_by { |engine, _| engine == "phpbb31" ? 0 : 1 }.each do |engine, suffix|
      db = BoardTransfer::Database.new(conn, "w_#{suffix}_")
      fixture(db, template, "#{base}#{suffix}_", engine)
      table = alert_schema(db, engine)
      db = BoardTransfer::Database.new(conn, "w_#{suffix}_")
      if table
        earlier = db.snapshot(write: true) do
          expected = seed(db, table)
          check(capture(root, db, engine, nil) == [[], []], "Enabled by default")
          ENV.delete("HISTORY_KEY_FILE")
          rejects(/HISTORY_KEY_FILE/) { capture(root, db, engine, "yes") }
          ENV["HISTORY_KEY_FILE"] = key
          tables, rows = capture(root, db, engine, "yes")
          check(tables == [table] && rows.map { |r| r["data"] } == expected, "Source drift or excluded owner leak")
          check(rows.all? { |r| r["member"] == 77 && r["original"] == { "member" => 77 } }, "Unexpected target link")
          rows
        end
      else
        check(capture(root, db, engine, "yes") == [[], []], "Captured unsupported native types")
      end
      ENV.delete("PRESERVE_ALERTS")
      input = rubyboard_export(root, earlier)
      trial = BoardMove::NativeTarget.new(db, engine)
      trial.write(input)
      check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows == [[1]], "Rehearsal left private records")
      destination = BoardMove::NativeTarget.new(db, engine)
      destination.write(input, apply: trial.approval)
      if table
        check(db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows == [[0]], "Delivered an old notification")
      end
      id = destination.accounts.ids.fetch(1)
      check(reread(root, db, engine) == earlier.map { |row| row.merge("member" => id) }, "Lost original or misassigned owner")
      case engine
      when /^phpbb/ then db.update("users", "user_id", id, user_regdate: 1_700_000_000)
      when /^smf/ then db.update("members", "id_member", id, date_registered: 1_700_000_000)
      else db.update("users", "uid", id, regdate: 1_700_000_000)
      end
      check(reread(root, db, engine) == earlier.map { |row| row.except("member") }, "Linked to a changed account")
      puts "#{engine} OK, #{table || 'protected return only'}, #{earlier.size} retained, no replay, changed account detached"
    end
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
