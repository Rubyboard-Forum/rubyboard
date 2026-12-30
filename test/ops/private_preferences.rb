#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX for fresh synthetic tables.
# The fixture uses an ephemeral in-memory history key. Test rows roll back.
#   DISPOSABLE_TEST=yes ruby test/ops/private_preferences.rb
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_private_preferences"

abort "Choose a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.empty?
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use an unused prefix and a local socket" unless /\A[A-Za-z0-9_]{1,28}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a fresh prefix" unless BoardTransfer::Database.new(connection, prefix).table_names.empty?

class PrivateFixture
  attr_reader :rows, :history_key

  def initialize
    @history_key = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    @rows = []
  end

  def add(type, **fields)
    @rows << fields.merge("type" => type)
  end
end

class Accounts
  def ids = { 1 => 101, 2 => 102, 3 => 103, 4 => 104 }
  def guest?(row) = row["author"] == 4
end

def rejects
  yield
  raise "Unsafe preference accepted"
rescue BoardMove::Invalid
  nil
end

def setup_tables(db, engine)
  if engine.start_with?("smf")
    db.query("CREATE TABLE {prefix}settings (variable VARCHAR(80) PRIMARY KEY,value TEXT) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}members (id_member INT PRIMARY KEY,date_registered INT,member_name VARCHAR(80),
      is_activated INT DEFAULT 10,pm_ignore_list TEXT,buddy_list TEXT) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}boards (id_board INT PRIMARY KEY,name VARCHAR(80)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}topics (id_topic INT PRIMARY KEY,id_first_msg INT,id_member_started INT,is_sticky INT DEFAULT 0) ENGINE=InnoDB")
    %w[members id_member date_registered member_name boards id_board name topics id_topic id_first_msg]
  elsif engine == "mybb18"
    db.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY,regdate INT,username VARCHAR(80)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}forums (fid INT PRIMARY KEY,name VARCHAR(80),type CHAR DEFAULT 'f') ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}threads (tid INT PRIMARY KEY,firstpost INT,dateline INT,uid INT,sticky INT DEFAULT 0) ENGINE=InnoDB")
    %w[users uid regdate username forums fid name threads tid firstpost]
  else
    db.query("CREATE TABLE {prefix}users (user_id INT PRIMARY KEY,user_regdate INT,username VARCHAR(80)) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}forums (forum_id INT PRIMARY KEY,forum_name VARCHAR(80),forum_type INT DEFAULT 1) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}topics (topic_id INT PRIMARY KEY,topic_first_post_id INT,topic_time INT,
      topic_poster INT,topic_type INT DEFAULT 0) ENGINE=InnoDB")
    %w[users user_id user_regdate username forums forum_id forum_name topics topic_id topic_first_post_id]
  end
end

BoardMove::ENGINES.each do |engine|
  php = engine.start_with?("phpbb")
  smf = engine.start_with?("smf")
  package = PrivateFixture.new
  key = package.history_key
  fixture = "#{prefix}#{engine}_"
  db = BoardTransfer::Database.new(connection, fixture)
  users, uid, stamp, username, boards, board_id, title, threads, tid, first = setup_tables(db, engine)
  if engine == "phpbb30"
    db.query("CREATE TABLE {prefix}topics_watch (user_id INT,topic_id INT) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}forums_watch (user_id INT,forum_id INT) ENGINE=InnoDB")
  elsif engine == "mybb18"
    db.query("CREATE TABLE {prefix}forumsubscriptions (uid INT,fid INT) ENGINE=InnoDB")
  end
  BoardMove::NativeHistoryStore.new(db, engine, key).prepare!
  db = BoardTransfer::Database.new(connection, fixture)
  db.snapshot(write: true) do
    %w[Owner Peer Author].each_with_index { |name, i| db.insert(users, uid => 101 + i, stamp => 100, username => name) }
    db.insert(boards, board_id => 322, title => "Lens")
    db.insert(threads, tid => 211, first => 411)
    if smf
      db.query("INSERT INTO {prefix}settings VALUES ('enable_buddylist','1'),('posts_apply_ignore_list','1')")
      db.update(users, uid, 101, pm_ignore_list: "102")
    end
    issues = []
    report = lambda do |kind, id, reason|
      raise "Sensitive warning" unless kind == "private_preference" && [1, 101].include?(id) &&
        !reason.match?(/secret|Owner|Peer|Author|Lens|\d/i)
      issues << [id, reason]
    end
    build = -> { BoardMove::NativePrivatePreferences.new(db, engine, issue: report) }
    adapter = build.call
    raise "Empty preferences" if adapter.any?
    mapping = { accounts: Accounts.new, topics: { 11 => 211 }, forums: { 22 => 322 } }
    prefs = %w[archive quiet block ignore].map do |kind|
      { "type" => "preference", "kind" => kind, "member" => 1, "peer" => 2 }
    end
    prefs << prefs.last.merge("peer" => 3) if smf
    prefs << { "type" => "preference", "kind" => "mute", "member" => 1, "forum" => 22 }
    prefs << { "type" => "follow", "kind" => "bookmark", "member" => 1, "topic" => 11 }
    search = { "type" => "saved_search", "member" => 1, "forum" => 22, "name" => "Café",
      "filters" => { "q" => "secret lens", "author" => "Author" }, "author_id" => 3 }
    prefs << search
    prefs << { "type" => "saved_search", "member" => 1, "forum" => 0, "name" => "Unscoped", "filters" => { "q" => "secret" } }
    prefs.each { |row| adapter.add(row) }
    raise "No private preferences" unless adapter.any?
    sub = adapter.add("type" => "follow", "kind" => "subscription", "member" => 1, "topic" => 11)
    watch = adapter.add("type" => "preference", "kind" => "watch", "member" => 1, "forum" => 22)
    raise "Unsafe subscription" unless sub == (engine == "phpbb30")
    raise "Unsafe forum watch" unless watch == %w[phpbb30 mybb18].include?(engine)
    rejects { adapter.add(prefs.first) }
    rejects { adapter.add(search.merge("name" => "CAFÉ")) }
    rejects { build.call.add(prefs.first.merge("peer" => 1)) }
    rejects { build.call.add(prefs.first.merge("extra" => "secret")) }
    rejects do
      invalid = build.call
      invalid.add(prefs.first.merge("peer" => 4))
      invalid.apply(BoardMove::NativeHistory.new(db, engine, package), **mapping)
    end
    rejects do
      invalid = build.call
      21.times { |i| invalid.add(search.merge("name" => "Saved #{i}")) }
    end
    expected = [
      { "type" => "preference", "kind" => "archive", "member" => 101, "peer" => 102 },
      { "type" => "preference", "kind" => "quiet", "member" => 101, "peer" => 102 }
    ]
    expected << { "type" => "preference", "kind" => "block", "member" => 101, "peer" => 102 } if php
    expected << { "type" => "preference", "kind" => "ignore", "member" => 101, "peer" => 103 } if smf
    expected << { "type" => "preference", "kind" => "mute", "member" => 101, "forum" => 322 } unless smf
    expected << { "type" => "follow", "kind" => "bookmark", "member" => 101, "topic" => 211 } unless php
    expected << search.merge("member" => 101, "author_id" => 103, "forum" => 322)
    expected << prefs.last.merge("member" => 101)
    expected << { "type" => "follow", "kind" => "subscription", "member" => 101, "topic" => 211 } if sub
    expected << { "type" => "preference", "kind" => "watch", "member" => 101, "forum" => 322 } if watch
    history = BoardMove::NativeHistory.new(db, engine, package)
    adapter.apply(history, **mapping)
    raise "Missing history warning" unless issues.size == expected.size && issues.all? { |id, _| id == 1 }
    issues.clear
    history.prepare
    adapter.apply(history, **mapping)
    history.finish
    raise "Unexpected warnings" unless issues.empty?
    raise "Plaintext in storage" if db.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.join.include?("secret lens")
    saved = []
    BoardMove::NativeHistoryStore.new(db, engine, key).read { |row| saved << row }
    raise "Unexpected saved preference" unless saved.size == expected.size &&
      saved.all? { |row| row["kind"] == "private_preference" && row["member"] == 101 }

    read = lambda do |records: saved, members: Set[101, 102, 103], forums: Set[322], topics: Set[211]|
      issues.clear
      out = PrivateFixture.new
      build.call.export(out, saved: records, members: members, forums: forums, topics: topics)
      out.rows
    end
    raise "Round trip" unless read.call == expected && issues.empty?
    rejects { read.call(records: saved + [saved.first]) }
    rejects { read.call(records: [saved.first.merge("member" => 102)]) }
    raise "Excluded owner" unless read.call(members: Set[102, 103]).empty? && issues.size == expected.size
    raise "Excluded forum" unless read.call(forums: Set.new) == expected.reject { |row| row["forum"] == 322 }
    raise "Excluded topic" unless read.call(topics: Set.new) == expected.reject { |row| row["topic"] == 211 }
    [
      [users, uid, 101, stamp, 99, 100, "member"],
      [users, uid, 102, stamp, 99, 100, "peer"],
      [users, uid, 103, username, "Other", "Author", "author_id"],
      [boards, board_id, 322, title, "Elsewhere", "Lens", "forum"],
      [threads, tid, 211, first, 999, 411, "topic"]
    ].each do |table, index, id, field, changed, original, reference|
      db.update(table, index, id, field => changed)
      keep = expected.reject { |row| row[reference] == id || (id == 103 && row["peer"] == id) }
      raise "Reused #{reference}" unless read.call == keep && issues.size == expected.size - keep.size
      db.update(table, index, id, field => original)
    end
    if watch
      if sub
        db.insert("topics_watch", user_id: 101, topic_id: 211)
        db.insert("forums_watch", user_id: 101, forum_id: 322)
      else
        db.insert("forumsubscriptions", uid: 101, fid: 322)
      end
      raise "Restored a second subscription" unless read.call == expected.reject { |r| %w[watch subscription].include?(r["kind"]) }
    end
    if smf
      db.update(users, uid, 101, pm_ignore_list: "102,103")
      raise "Duplicate native ignore" unless read.call == expected.reject { |row| row["kind"] == "ignore" } && issues.empty?
      db.query("UPDATE {prefix}settings SET value='0' WHERE variable='posts_apply_ignore_list'")
      raise "Inactive native ignore" unless read.call == expected && issues.empty?
    end
  end
  raise "Private records left after rollback" unless db.query("SELECT seq FROM {prefix}rubyboard_history").rows == [[0]]
  puts "#{engine}: sealed preferences, saved searches, native overlap, reused IDs and rollback passed"
end
connection.close
