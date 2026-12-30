#!/usr/bin/env ruby
# Standalone SQL checks using fresh synthetic table clones and the immutable
# application's real discussion readers and writers.
require "securerandom"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
abort "Unknown profile selection" unless (ARGV - profiles.keys).empty?
profiles = profiles.slice(*ARGV) if ARGV.any?
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose existing synthetic schemas and private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Private socket-only laboratory required" unless connection.query("SELECT @@skip_networking").rows == [[1]]

def check(value, error)
  raise error unless value
end

def rejects
  yield
  raise "Expected invalid native topic views"
rescue BoardTransfer::Invalid
  true
end

# Unexpected library exceptions and silently accepted malformed fixtures
# are separate findings. Continue checking other cases before failing.
def malformed(findings, label)
  yield
  findings << "#{label}: accepted malformed native view storage"
rescue BoardTransfer::Invalid
  nil
rescue StandardError => error
  findings << "#{label}: raised #{error.class} instead of BoardTransfer::Invalid"
end

def source_rows(db, engine, forum, directory, name)
  path = File.join(directory, name)
  BoardTransfer::Source.new(db, engine).read(path, ids: [forum])
  rows = []
  BoardTransfer::Reader.new(path).each { |row| rows << row }
  rows
end

def queue_row(db, id, count)
  count.times { db.insert("threadviews", tid: id) }
end

def set_delayed(db, value)
  db.query("DELETE FROM {prefix}settings WHERE name='delayedthreadviews'")
  db.insert("settings", name: "delayedthreadviews", title: "", description: "",
    optionscode: "", value: value, disporder: 0, gid: 0) unless value.nil?
end

schema = "rb_topic_views54_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
findings = []
begin
  connection.query("USE #{schema}")
  profiles.each do |engine, suffix|
    phpbb = engine.start_with?("phpbb")
    smf = engine.start_with?("smf")
    if phpbb
      forum, topic, post, user, forum_id, topic_id, view = %w[forums topics posts users forum_id topic_id topic_views]
      maximum = engine == "phpbb33" ? 2**32-1 : 2**24-1
    elsif smf
      forum, topic, post, user, forum_id, topic_id, view = %w[boards topics messages members id_board id_topic num_views]
      maximum = 2**32-1
    else
      forum, topic, post, user, forum_id, topic_id, view = %w[forums threads posts users fid tid views]
      maximum = 2**32-1
    end
    db = BoardTransfer::Database.new(connection, "views_#{suffix}_")
    tables = [forum, topic, post, user]
    tables << "settings" unless phpbb || smf
    tables.each do |table|
      db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{base}#{suffix}_#{table}")
      db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    end
    criteria = phpbb ? "forum_type=1" : smf ? "redirect=''" : "type='f' AND linkto=''"
    db.query("INSERT INTO {prefix}#{forum} SELECT * FROM #{template}.#{base}#{suffix}_#{forum} WHERE #{criteria} LIMIT 1")
    destination = db.query("SELECT #{forum_id} FROM {prefix}#{forum}").rows.dig(0,0)
    check(destination.is_a?(Integer), "No synthetic destination discussion forum")
    unless phpbb || smf
      db.update(forum, forum_id, destination, allowhtml: 0, allowmycode: 0)
      # Exact stock MyBB threadviews field and index. InnoDB keeps the
      # isolated test's fixtures transactional, unlike the default installer.
      db.query("CREATE TABLE {prefix}threadviews (tid INT UNSIGNED NOT NULL DEFAULT 0, KEY (tid)) ENGINE=InnoDB")
      set_delayed(db, "1")
    end

    Dir.mktmpdir("native-topic-views-") do |dir|
      file = File.join(dir, "discussions")
      BoardTransfer.new_file(file) do |io|
        writer = BoardTransfer::Writer.new(io, "rubyboard")
        writer.add("forum", id: 1, name: "Synthetic board")
        writer.add("topic", id: 2, title: "Long synthetic topic", pinned: false, locked: false, views: 12345)
        260.times { |i| writer.add("post", id: i + 10, time: 1600000000 + i, name: "Guest", author: 0, body: "Synthetic post #{i}") }
        writer.add("topic", id: 3, title: "Zero views", pinned: false, locked: false, views: 0)
        2.times { |i| writer.add("post", id: i + 300, time: 1600001000 + i, name: "Guest", author: 0, body: "Synthetic next topic #{i}") }
        writer.finish
      end
      if engine == "mybb18"
        next_id = db.query("SELECT AUTO_INCREMENT FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name='#{db.identity.last}threads'").rows.dig(0,0)
        check(next_id.is_a?(Integer) && next_id.positive?, "No next native thread ID")
        queue_row(db, next_id, 2)
        rejects { BoardTransfer::Target.new(db, engine, { 1 => destination }).write(file) }
        check(db.query("SELECT COUNT(*) FROM {prefix}threads").rows == [[0]] &&
          db.query("SELECT COUNT(*) FROM {prefix}posts").rows == [[0]] &&
          db.query("SELECT COUNT(*) FROM {prefix}threadviews").rows == [[2]], "Orphan delayed views altered trial state")
        db.query("DELETE FROM {prefix}threadviews WHERE tid=#{next_id}")
      end
      target = BoardTransfer::Target.new(db, engine, { 1 => destination })
      target.write(file)
      check(db.query("SELECT COUNT(*) FROM {prefix}#{topic}").rows == [[0]], "Trial wrote native topics")
      target.write(file, apply: target.approval)
      actual = db.query("SELECT #{topic_id},#{view} FROM {prefix}#{topic} ORDER BY #{topic_id}").rows
      first, second = actual.map(&:first)
      check(actual.map(&:last) == [12345,0], "Native writer lost view counts")
      adapter = BoardTransfer::TopicViews.new(db, engine)
      check(adapter.read([first,second]) == { first=>12345, second=>0 }, "Native view read disagrees with storage")
      check(adapter.read([]) == {} && adapter.fields(0) == { view=>0 }, "Zero view count not accepted")
      check(adapter.fields(maximum) == { view=>maximum }, "Native maximum not accepted")
      [maximum+1, 2**63, -1, 1.0, "2", nil].each { |value| rejects { adapter.fields(value) } }
      rejects { adapter.read([first, 4_000_000_000]) }
      db.snapshot(write: true, commit: false) do
        db.update(topic, topic_id, first, view => maximum)
        check(adapter.read([first]) == { first=>maximum }, "Native upper boundary read failed")
      end
      check(adapter.read([first]) == { first=>12345 }, "Rollback left view count modified")

      expected_views = { first=>12345, second=>0 }
      if engine == "mybb18"
        queue_row(db, first, 3)
        queue_row(db, second, 2)
        queue_row(db, 3_900_000_000, 1)
        expected_views = { first=>12348, second=>2 }
        check(BoardTransfer::TopicViews.new(db, engine).read([first,second]) == expected_views, "Enabled queue counts incorrect")
        check(BoardTransfer::TopicViews.new(db, engine).read([second]) == { second=>2 }, "Unselected queues affected total")
        rejects { BoardTransfer::TopicViews.new(db, engine).check_destination!(3_900_000_000) }
        set_delayed(db, "0")
        check(BoardTransfer::TopicViews.new(db, engine).read([first,second]) == { first=>12345, second=>0 }, "Disabled queue was added")
        [nil, "invalid"].each do |setting|
          set_delayed(db, setting)
          rejects { BoardTransfer::TopicViews.new(db, engine).read([first,second]) }
        end
        db.insert("settings", name: "delayedthreadviews", title: "", description: "",
          optionscode: "", value: "1", disporder: 0, gid: 0)
        rejects { BoardTransfer::TopicViews.new(db, engine).read([first,second]) }
        set_delayed(db, "1")
      end
      exported = source_rows(db, engine, destination, dir, "source-return")
      exported_topics = exported.select { |row| row["type"] == "topic" }
      check(exported_topics.map { |row| [row["id"],row["views"]] }.to_h == expected_views,
        "Source page-boundary views lost or applied twice")
      check(exported_topics.size == 2 && exported.count { |row| row["type"] == "post" } == 262,
        "Discussion pagination dropped or duplicated native rows")
      if engine == "mybb18"
        check(db.query("SELECT COUNT(*) FROM {prefix}threadviews").rows == [[6]], "Reader changed queue")
      end
    end
    puts "#{engine}: stock #{maximum} maximum, zero/nonzero, rollback, actual Source/Target with 262 posts across pages passed"
  end

  # Reduced synthetic schema checks independent of native stock defaults.
  fallback = BoardTransfer::Database.new(connection, "reduced_")
  fallback.query("CREATE TABLE {prefix}topics (topic_id INT PRIMARY KEY) ENGINE=InnoDB")
  fallback.query("INSERT INTO {prefix}topics VALUES (1),(2)")
  absent = BoardTransfer::TopicViews.new(fallback, "phpbb33")
  check(absent.read([1,2]) == { 1=>0, 2=>0 } && absent.fields(0) == {}, "Missing counter not tolerated")
  rejects { absent.fields(1) }
  fallback.query("ALTER TABLE {prefix}topics ADD topic_views SMALLINT NULL DEFAULT NULL")
  signed = BoardTransfer::TopicViews.new(fallback, "phpbb33")
  check(signed.fields(32767) == { "topic_views"=>32767 }, "Signed width incorrect")
  rejects { signed.fields(32768) }
  rejects { signed.read([1]) }
  fallback.update("topics", "topic_id", 1, topic_views: -1)
  rejects { signed.read([1]) }
  fallback.query("ALTER TABLE {prefix}topics MODIFY topic_views VARCHAR(8)")
  rejects { BoardTransfer::TopicViews.new(fallback, "phpbb33") }
  fallback.query("UPDATE {prefix}topics SET topic_views=0")
  fallback.query("ALTER TABLE {prefix}topics MODIFY topic_views INT NOT NULL DEFAULT 0, DROP PRIMARY KEY")
  fallback.query("DELETE FROM {prefix}topics")
  fallback.query("INSERT INTO {prefix}topics VALUES (1,9),(1,10)")
  malformed(findings, "duplicate topic identifier and missing selected ID") do
    BoardTransfer::TopicViews.new(fallback,"phpbb33").read([1,2])
  end
  fallback.query("ALTER TABLE {prefix}topics MODIFY topic_views BIGINT UNSIGNED NOT NULL")
  huge = BoardTransfer::TopicViews.new(fallback,"phpbb33")
  check(huge.fields(2**63-1) == { "topic_views"=>2**63-1 }, "Portable 64-bit bound rejected")
  rejects { huge.fields(2**63) }

  malformed_db = BoardTransfer::Database.new(connection, "badqueue_")
  malformed_db.query("CREATE TABLE {prefix}threads (tid INT PRIMARY KEY, views INT UNSIGNED NOT NULL) ENGINE=InnoDB")
  malformed_db.query("INSERT INTO {prefix}threads VALUES (1,5)")
  malformed_db.query("CREATE TABLE {prefix}threadviews (wrong_tid INT) ENGINE=InnoDB")
  malformed_db.query("CREATE TABLE {prefix}settings (name VARCHAR(60), value TEXT) ENGINE=InnoDB")
  malformed_db.query("INSERT INTO {prefix}settings VALUES ('delayedthreadviews','1')")
  rejects { BoardTransfer::TopicViews.new(malformed_db,"mybb18") }
  malformed_db.query("ALTER TABLE {prefix}threadviews CHANGE wrong_tid tid VARCHAR(20)")
  malformed_db.insert("threadviews", tid: "1")
  malformed(findings, "MyBB noninteger queue thread identifier") do
    BoardTransfer::TopicViews.new(malformed_db,"mybb18").read([1])
  end
  malformed_db.query("ALTER TABLE {prefix}threadviews MODIFY tid INT UNSIGNED")
  malformed_db.query("ALTER TABLE {prefix}settings DROP COLUMN value")
  rejects { BoardTransfer::TopicViews.new(malformed_db,"mybb18").read([1]) }
  malformed_db.query("DELETE FROM {prefix}threadviews")
  check(BoardTransfer::TopicViews.new(malformed_db,"mybb18").read([1]) == { 1=>5 }, "Empty queue needs no delayed setting")
  puts "Reduced schema: missing fields, signed and portable bounds, null/negative counts, malformed/missing queue setting and empty queue checked"
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
unless findings.empty?
  warn findings.join("\n")
  abort "Malformed-schema regressions failed (#{findings.size})"
end
