#!/usr/bin/env ruby
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_preferences"

engine = ARGV.fetch(0)
abort "Use a fresh disposable native read tracking prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,28}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

class ReadFixturePackage
  attr_reader :records
  def initialize = @records = []
  def add(kind, **row) = @records << row.merge(type: kind)
  def positions = @records.select { |row| row[:type] == "preference" && row[:kind] == "read" }.to_h { |row| [[row[:member], row[:topic]], row[:post]] }
  def issues = @records.select { |row| row[:type] == "issue" && row[:kind] == "read" }
end

def check(condition, message)
  raise message unless condition
end

def setup_schema(db, profile, engine, settings: true, forum_marks: true, topic_marks: true)
  db.query("CREATE TABLE {prefix}#{profile.topics} (#{profile.topic} INT UNSIGNED PRIMARY KEY, #{profile.forum} INT UNSIGNED NOT NULL) ENGINE=InnoDB")
  stamp = profile.stamp == profile.post ? ", id_msg_modified INT UNSIGNED NOT NULL DEFAULT 0" : ", #{profile.stamp} INT UNSIGNED NOT NULL"
  db.query("CREATE TABLE {prefix}#{profile.posts} (#{profile.post} INT UNSIGNED PRIMARY KEY, #{profile.topic} INT UNSIGNED NOT NULL#{stamp}, INDEX (#{profile.topic},#{profile.post})) ENGINE=InnoDB")
  forum_col = engine.start_with?("phpbb") ? ", forum_id INT UNSIGNED NOT NULL DEFAULT 0" : ""
  if topic_marks
    db.query("CREATE TABLE {prefix}#{profile.topic_marks} (#{profile.member} INT UNSIGNED NOT NULL, #{profile.topic} INT UNSIGNED NOT NULL, #{profile.marker} INT UNSIGNED NOT NULL#{forum_col}, PRIMARY KEY (#{profile.member},#{profile.topic}), INDEX (#{profile.topic})) ENGINE=InnoDB")
  end
  if forum_marks
    db.query("CREATE TABLE {prefix}#{profile.forum_marks} (#{profile.member} INT UNSIGNED NOT NULL, #{profile.forum} INT UNSIGNED NOT NULL, #{profile.marker} INT UNSIGNED NOT NULL, PRIMARY KEY (#{profile.member},#{profile.forum}), INDEX (#{profile.forum})) ENGINE=InnoDB")
  end
  if settings && engine.start_with?("phpbb")
    db.query("CREATE TABLE {prefix}users (user_id INT UNSIGNED PRIMARY KEY, user_lastmark INT UNSIGNED NOT NULL DEFAULT 0) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}config (config_name VARCHAR(50) PRIMARY KEY, config_value VARCHAR(50) NOT NULL) ENGINE=InnoDB")
    db.insert("config", config_name: "load_db_lastread", config_value: "1")
  elsif settings && engine == "mybb18"
    db.query("CREATE TABLE {prefix}settings (name VARCHAR(50) PRIMARY KEY, value VARCHAR(50) NOT NULL) ENGINE=InnoDB")
    db.insert("settings", name: "threadreadcut", value: "30")
  end
end

def seed_topic(db, profile, id, forum, posts)
  db.insert(profile.topics, profile.topic => id, profile.forum => forum)
  posts.each do |post, stamp|
    fields = { profile.post => post, profile.topic => id }
    if profile.stamp == profile.post
      fields["id_msg_modified"] = post
    else
      fields[profile.stamp] = stamp
    end
    db.insert(profile.posts, fields)
  end
end

def marker(db, profile, member, target, time, board: false)
  table, key = board ? [profile.forum_marks, profile.forum] : [profile.topic_marks, profile.topic]
  db.insert(table, profile.member => member, key => target, profile.marker => time)
end

def extract(db, engine, members, forums, topics, posts)
  result = ReadFixturePackage.new
  BoardMove::NativePreferences.new(db, engine).export(result, members: members, forums: forums, topics: topics, posts: posts)
  positions = result.records.count { |record| record[:type] == "preference" && record[:kind] == "read" }
  check(result.positions.size == positions, "Repeated read marker for a member/topic")
  result
end

def apply_mark(adapter, member, topic, post, issues)
  adapter.apply({ "kind" => "read", "member" => member, "topic" => topic, "post" => post, "time" => 0 },
    members: { member => member }, forums: {}, topics: { topic => topic }, posts: { post => post }, issues: issues)
end

begin
  phpbb = engine.start_with?("phpbb")
  smf = engine.start_with?("smf")
  profile = phpbb ? BoardMove::NativeReadMarks::PHPBB : smf ? BoardMove::NativeReadMarks::SMF : BoardMove::NativeReadMarks::MYBB
  base = Time.now.to_i - 3600
  old = base - 60 * 86_400
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Read tracking prefix already exists")
  setup_schema(db, profile, engine)
  topics = {
    20 => [10, [[100, base + 10], [101, base + 20], [102, base + 30]]],
    21 => [10, [[110, base + 10], [111, base + 40], [112, base + 20]]],
    22 => [11, [[120, base + 15], [121, base + 35]]],
    23 => [10, [[131, base + 10], [132, base + 20]]],
    24 => [99, [[140, base + 10]]],
    25 => [12, [[150, base + 50], [151, base + 50]]],
    26 => [12, [[160, old], [161, old + 10]]],
    27 => [12, (200..460).map { |id| [id, base + id] }],
    28 => [12, [[500, base + 500], [501, base + 501], [502, base + 502]]]
  }
  105.times { |index| topics[1000 + index] = [12, [[2000 + index, base + 1000 + index]]] }
  topics.each { |topic, (forum, posts)| seed_topic(db, profile, topic, forum, posts) }
  included_topics = topics.keys.to_set
  included_posts = topics.values.flat_map { |_, posts| posts.map(&:first) }.to_set - Set[132]
  members = Set[2, 3, 4, 5, 6, 8, *300..560]
  forums = Set[10, 11, 12]
  if phpbb
    (members + Set[99, 800, 801, 802, 803]).each { |member| db.insert("users", user_id: member, user_lastmark: member == 2 ? base + 25 : 0) }
    marker(db, profile, 2, 10, base + 15, board: true)
    marker(db, profile, 2, 20, base + 20)
    marker(db, profile, 3, 10, base + 25, board: true)
    marker(db, profile, 5, 10, base + 25, board: true)
    marker(db, profile, 5, 20, 0)
  elsif smf
    marker(db, profile, 2, 10, 111, board: true)
    marker(db, profile, 2, 20, 100)
    marker(db, profile, 3, 10, 111, board: true)
    marker(db, profile, 5, 10, 111, board: true)
    marker(db, profile, 5, 20, 0)
    # SMF log_boards stores visits to a board, not the unread cutoff.
    db.query("CREATE TABLE {prefix}log_boards (id_member INT UNSIGNED, id_board INT UNSIGNED, id_msg INT UNSIGNED) ENGINE=InnoDB")
    db.insert("log_boards", id_member: 8, id_board: 12, id_msg: 460)
    db.update("messages", "id_msg", 500, id_msg_modified: 700)
    marker(db, profile, 2, 28, 501)
  else
    marker(db, profile, 2, 10, base + 15, board: true)
    marker(db, profile, 2, 20, base + 20)
    marker(db, profile, 3, 10, base + 25, board: true)
    marker(db, profile, 5, 10, base + 25, board: true)
    marker(db, profile, 5, 20, 0)
    marker(db, profile, 6, 10, base + 25, board: true)
    marker(db, profile, 6, 20, base + 10)
  end
  marker(db, profile, 4, 23, smf ? 132 : base + 20)
  marker(db, profile, 4, 24, smf ? 140 : base + 10)
  marker(db, profile, 99, 20, smf ? 102 : base + 30)
  # More than one marker page, post page and topic page.
  (300..560).each { |member| marker(db, profile, member, 27, smf ? 450 : base + 450) }
  marker(db, profile, 4, 1104, smf ? 2104 : base + 1104)
  db = BoardTransfer::Database.new(connection, prefix)
  actual = db.snapshot { extract(db, engine, members, forums, included_topics, included_posts) }
  positions = actual.positions
  check(!positions.keys.any? { |member, topic| member == 99 || topic == 24 }, "Excluded member or forum received a mark")
  check(positions[[4, 23]] == 131 && !positions.values.include?(132), "Hidden marker did not retain the last included post")
  check(positions[[4, 1104]] == 2104, "Final topic page marker missing")
  check((300..560).all? { |member| positions[[member, 27]] == 450 }, "Batched long topic or final member marker lost")
  if phpbb
    check(positions[[2, 20]] == 101 && positions[[2, 21]] == 110 && positions[[2, 22]] == 120, "phpBB topic, board and global mark precedence")
    check(positions[[3, 20]] == 101 && positions[[3, 21]] == 110, "phpBB board marker or safe timestamp prefix lost")
    check(!positions.key?([5, 20]), "Explicit zero did not override wider phpBB marker")
  elsif smf
    check(positions[[2, 20]] == 100 && positions[[2, 21]] == 111 && !positions.key?([2, 22]), "SMF explicit topic or board cutoff lost")
    check(positions[[3, 20]] == 102 && positions[[3, 21]] == 111, "SMF board marker lost")
    check(!positions.key?([5, 20]) && !positions.key?([8, 27]), "SMF explicit zero or a mere board visit marked replies read")
    check(!positions.key?([2, 28]) && actual.issues.any? { |row| row[:id] == 28 }, "SMF edited unread post was skipped")
  else
    check(positions[[2, 20]] == 101 && positions[[2, 21]] == 110, "MyBB topic, board and timestamp precedence")
    check(positions[[3, 20]] == 101 && positions[[3, 21]] == 110, "MyBB safe timestamp prefix lost")
    check(positions[[5, 20]] == 101 && positions[[6, 20]] == 100, "MyBB explicit zero or conservative first-unread precedence")
    check(members.all? { |member| positions[[member, 26]] == 161 }, "MyBB database age floor not applied")
  end
  unless smf
    check(actual.issues.any? { |row| row[:id] == 21 && row[:reason].include?("shorter prefix") }, "Nonchronological cutoff omission not reported")
  end

  # No native cookie state is inferred when a source explicitly disables DB tracking.
  unless smf
    db.snapshot(write: true, commit: false) do
      if phpbb
        db.query("UPDATE {prefix}config SET config_value='0' WHERE config_name='load_db_lastread'")
      else
        db.query("UPDATE {prefix}settings SET value='0' WHERE name='threadreadcut'")
      end
      disabled = extract(db, engine, members, forums, included_topics, included_posts)
      check(disabled.issues.any? { |row| row[:reason].include?("browser") }, "Browser-only tracking omission not reported")
      if phpbb
        check(disabled.positions[[2, 20]] == 101 && disabled.positions[[2, 22]] == 120 && disabled.positions.keys.all? { |member, _| member == 2 }, "Cookie-mode phpBB should retain only stored global cutoff")
      else
        check(disabled.positions.empty?, "Browser-mode MyBB used stale database records")
      end
    end
  end

  db.snapshot(write: true, commit: false) do
    adapter = BoardMove::NativePreferences.new(db, engine)
    issues = []
    apply_mark(adapter, 800, 20, 101, issues)
    apply_mark(adapter, 801, 21, 111, issues)
    apply_mark(adapter, 802, 25, 150, issues)
    apply_mark(adapter, 803, 26, 160, issues)
    marker_rows = db.query("SELECT #{profile.member},#{profile.topic},#{profile.marker} FROM {prefix}#{profile.topic_marks} WHERE #{profile.member} BETWEEN 800 AND 803 ORDER BY #{profile.member}").rows
    expected = if smf
      [[800, 20, 101], [801, 21, 111], [802, 25, 150], [803, 26, 160]]
    else
      [[800, 20, base + 20], [801, 21, base + 19], [802, 25, base + 49], [803, 26, old]]
    end
    check(marker_rows == expected, "Destination timestamp/ID marker hid unread replies or lost exact prefix: #{marker_rows.inspect}")
    reread = extract(db, engine, Set[800, 801, 802, 803], forums, included_topics, included_posts)
    check(reread.positions[[800, 20]] == 101, "Exact read prefix failed on return")
    if smf
      check(reread.positions[[801, 21]] == 111 && reread.positions[[802, 25]] == 150 && issues.empty?, "SMF ID-based read position was approximated")
    else
      check(reread.positions[[801, 21]] == 110 && !reread.positions.key?([802, 25]), "Timestamp tie or nonchronological return hid unread replies")
      check([21, 25].all? { |topic| issues.any? { |row| row["id"] == topic && row["reason"].include?("shorter") } }, "Destination approximation unreported")
      if engine == "mybb18"
        check(issues.any? { |row| row["id"] == 26 && row["reason"].include?("age cutoff") }, "MyBB destination age limitation unreported")
      else
        check(reread.positions[[803, 26]] == 160, "phpBB old but exact read mark failed")
      end
    end
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}#{profile.topic_marks} WHERE #{profile.member} BETWEEN 800 AND 803").rows == [[0]], "Rehearsal left markers behind")

  reduced = BoardTransfer::Database.new(connection, prefix + "r_")
  check(reduced.table_names.empty?, "Reduced read fixture prefix already exists")
  setup_schema(reduced, profile, engine, settings: false, forum_marks: false)
  seed_topic(reduced, profile, 10, 1, [[10, base], [11, base + 100]])
  marker(reduced, profile, 2, 10, smf ? 10 : base)
  reduced = BoardTransfer::Database.new(connection, prefix + "r_")
  result = extract(reduced, engine, Set[2], Set[1], Set[10], Set[10, 11])
  check(result.positions == { [2, 10] => 10 }, "Reduced schema lost explicit marker")
  missing = BoardTransfer::Database.new(connection, prefix + "m_")
  check(missing.table_names.empty?, "Missing read fixture prefix already exists")
  setup_schema(missing, profile, engine, settings: false, forum_marks: false, topic_marks: false)
  seed_topic(missing, profile, 10, 1, [[10, base]])
  missing = BoardTransfer::Database.new(connection, prefix + "m_")
  check(extract(missing, engine, Set[2], Set[1], Set[10], Set[10]).positions.empty?, "Incomplete schema invented progress")
  issues = []
  apply_mark(BoardMove::NativePreferences.new(missing, engine), 2, 10, 10, issues)
  check(issues.size == 1 && issues.first["kind"] == "read", "Missing destination marker table not reported")

  puts "#{engine}: effective unread state pass (explicit and wider marks, age/config, ordered prefixes, batched rows, tie-safe return, reduced schemas)"
ensure
  connection.close
end
