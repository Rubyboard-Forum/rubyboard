#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_fixture TEMPLATE_PREFIX=qa123 ruby test/ops/native_watch_history.rb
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
  raise "Expected watch state rejection"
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

def seed(db, engine)
  case engine
  when /phpbb/
    db.insert("forums_watch", user_id: 71, forum_id: 72, notify_status: 1)
    db.insert("topics_watch", user_id: 71, topic_id: 73, notify_status: 1)
    db.insert("topics_watch", user_id: 71, topic_id: 74, notify_status: 0)
    db.insert("topics_watch", user_id: 999, topic_id: 73, notify_status: 1)
  when "mybb18"
    db.insert("threadsubscriptions", sid: 81, uid: 71, tid: 73, notification: 1, dateline: 1_512_345_678)
    db.insert("threadsubscriptions", sid: 82, uid: 71, tid: 74, notification: 2, dateline: 0)
  else
    db.insert("log_topics", id_member: 71, id_topic: 73, id_msg: 777, unwatched: 1)
    db.insert("log_topics", id_member: 71, id_topic: 74, id_msg: 0, unwatched: 1)
  end
end

LINKS = { "member" => Set[71], "topic" => Set[73, 74], "forum" => Set[72] }.freeze
def discussions(pkg, engine)
  BoardTransfer.new_file(pkg.discussions) do |file|
    writer = BoardTransfer::Writer.new(file, engine)
    writer.add("forum", id: 2, name: "Synthetic board")
    [3, 4].each do |id|
      writer.add("topic", id: id, title: "Test topic #{id}", pinned: false, locked: false)
      writer.add("post", id: id, author: 1, name: "Reader", time: 1_600_000_000, body: "Synthetic text")
    end
    writer.finish
  end
end

def capture(root, db, engine, option)
  ENV["PRESERVE_WATCHES"] = option
  dir = Dir.mktmpdir("source", root)
  BoardMove::Package.new(dir).write(engine) do |pkg|
    discussions(pkg, engine)
    BoardMove::WatchHistory.new(db, engine).export(pkg, links: LINKS)
  end
  check(!File.read(File.join(dir, "records.jsonl")).match?(/1512345678|unwatched|notify_status/), "Readable state in private records")
  rows = []
  BoardMove::Package.new(dir).each { |item| rows << item["record"] if item["type"] == "history" }
  rows
end

def rubyboard_export(root, rows, engine)
  dir = Dir.mktmpdir("return", root)
  BoardMove::Package.new(dir).write("rubyboard") do |pkg|
    discussions(pkg, "rubyboard")
    pkg.add("section", id: 1, name: "Fixture", position: 1)
    pkg.add("branch", id: 2, section: 1, parent: 0, position: 1, description: "", access: "staff")
    pkg.add("member", id: 1, name: "Reader", status: "active", time: 1_500_000_000)
    if engine.start_with?("smf")
      pkg.add("preference", kind: "read", member: 1, topic: 3, post: 3)
    else
      pkg.add("preference", kind: "watch", member: 1, forum: 2) if engine.start_with?("phpbb")
      pkg.add("follow", kind: "subscription", member: 1, topic: 3)
      # No follow for topic 4. History alone may never recreate it.
    end
    rows.each { |row| pkg.add_history(BoardMove::HistoryRecord.remap(row) { |_, id| id - 70 }, preserved: true) }
  end
  dir
end

def check_native(db, target, engine)
  owner, forum, topic = target.accounts.ids.fetch(1), target.forums.fetch(2), target.topics.fetch(3)
  case engine
  when /phpbb/
    expected = engine == "phpbb30" ? [] : [[owner, topic, 1]]
    check(db.query("SELECT user_id,topic_id,notify_status FROM {prefix}topics_watch").rows == expected, "Wrong phpBB topic status")
    expected = engine == "phpbb30" ? [] : [[owner, forum, 1]]
    check(db.query("SELECT user_id,forum_id,notify_status FROM {prefix}forums_watch").rows == expected, "Wrong phpBB forum status")
  when "mybb18"
    check(db.query("SELECT uid,tid,notification,dateline FROM {prefix}threadsubscriptions").rows == [[owner, topic, 0, 1_512_345_678]], "MyBB date or delivery changed")
  else
    marks = db.query("SELECT id_member,id_topic,id_msg,unwatched FROM {prefix}log_topics ORDER BY id_topic").rows
    check(marks == [[owner, topic, target.posts.fetch(3), 1], [owner, target.topics.fetch(4), 0, 1]], "Incorrect SMF mute or read progress")
    check(db.query("SELECT COUNT(*) FROM {prefix}log_notify").rows == [[0]], "SMF mute created a subscription")
  end
end

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic templates on a local socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Networking must be disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_watch_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("watch") do |root|
    key = File.join(root, "history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key
    profiles.each do |engine, suffix|
      db = BoardTransfer::Database.new(conn, "w_#{suffix}_")
      fixture(db, template, "#{base}#{suffix}_", engine)
      db = BoardTransfer::Database.new(conn, "w_#{suffix}_")
      if engine == "smf20" && !db.query("SHOW COLUMNS FROM {prefix}log_topics").rows.map(&:first).include?("unwatched")
        check(capture(root, db, engine, "yes").empty?, "Invented a stock SMF 2.0 mute flag")
        db.query("ALTER TABLE {prefix}log_topics ADD unwatched TINYINT NOT NULL DEFAULT 0")
      end
      rows = db.snapshot(write: true) do
        seed(db, engine)
        check(capture(root, db, engine, nil).empty?, "Watch history enabled by default")
        ENV.delete("HISTORY_KEY_FILE")
        rejects(/HISTORY_KEY_FILE/) { capture(root, db, engine, "yes") }
        ENV["HISTORY_KEY_FILE"] = key
        capture(root, db, engine, "yes")
      end
      check(rows.size == (engine.start_with?("phpbb") ? 3 : 2), "Excluded owner exposed or missing state")
      check(rows.all? { |r| r["original"]["member"] == 71 && !r["data"].key?("notification") }, "Wrong owner or delivery state leaked")
      dir = rubyboard_export(root, rows, engine)
      ENV.delete("RESTORE_WATCHES")
      ordinary = BoardMove::NativeTarget.new(db, engine)
      ordinary.write(dir)
      check(!ordinary.restorations.key?(:watches), "Automatic restoration")
      ENV["RESTORE_WATCHES"] = "yes"
      trial = BoardMove::NativeTarget.new(db, engine)
      trial.write(dir)
      rejects(/changed/) { BoardMove::NativeTarget.new(db, engine).write(dir, apply: ordinary.approval) }
      target = BoardMove::NativeTarget.new(db, engine)
      target.write(dir, apply: trial.approval)
      check_native(db, target, engine)
      archived = []
      BoardMove::NativeHistoryStore.new(db, engine, BoardMove::HistoryCipher.load!).read do |r|
        archived << r if r["kind"] == "watch_state"
      end
      check(archived.map { |r| r.except(*LINKS.keys) } == rows.map { |r| r.except(*LINKS.keys) }, "Original state lost")
      check(archived.all? { |r| r["member"] == target.accounts.ids.fetch(1) }, "Wrong mapped member")
      ENV.delete("PRESERVE_WATCHES")
      output = Dir.mktmpdir("returned", root)
      BoardMove::NativeSource.new(db, engine).read(output)
      returned = []
      BoardMove::Package.new(output).each do |item|
        returned << item["record"] if item.dig("record", "kind") == "watch_state"
      end
      check(returned == archived, "Archived watches lost or rebound during native extraction")
      puts "#{engine} OK #{archived.size} archived, #{target.restorations.fetch(:watches)}"
    end
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
