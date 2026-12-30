#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX for fresh synthetic tables.
# TEMPLATE_PREFIX identifies a disposable, installed phpBB template. Only
# definitions are copied. The CLI needs committed synthetic rows to read.
#   DISPOSABLE_TEST=yes ruby test/ops/global_announcements.rb phpbb30
#   DISPOSABLE_TEST=yes ruby test/ops/global_announcements.rb phpbb33
require "open3"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_accounts"

engine = ARGV.fetch(0)
abort "Choose a disposable phpBB template" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb33].include?(engine)
prefix, template = ENV.fetch("PREFIX"), ENV.fetch("TEMPLATE_PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use an unused prefix and a local socket" unless [prefix, template].all? { |s| /\A[A-Za-z0-9_]{1,28}\z/.match?(s) } &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Use a fresh prefix" unless db.table_names.empty?
tables = BoardTransfer::Database.new(connection, template).table_names
abort "Missing native template" unless (%w[forums topics posts users] - tables).empty?
(tables - %w[rubyboard_history]).each do |table|
  db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
end
%w[forums users topics posts bookmarks].each { |table| db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB") }
db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")

def export(engine)
  Dir.mktmpdir("global-announcements-") do |tmp|
    directory = File.realpath(tmp)
    env = { "OFFLINE_COPY" => "yes", "MEDIA_ROOT" => nil, "HISTORY_KEY_FILE" => nil, "FORUMS" => nil }
    cli = File.expand_path("../../bin/forum-move", __dir__)
    _, err, status = Open3.capture3(env, cli, "read", engine, directory)
    raise "Native extraction failed: #{err}" unless status.success?
    package = BoardMove::Package.new(directory)
    metadata = []
    package.each { |row| metadata << row }
    raise "Wrong source profile" unless package.engine == engine
    content = []
    BoardTransfer::Reader.new(package.discussions).each { |row| content << row }
    raise "Unapproved or orphan content leaked" if JSON.generate([metadata, content]).include?("Withheld")
    [content, metadata.group_by { |row| row.fetch("type") }]
  end
end

# 3.0 includes/functions_posting.php stores POST_GLOBAL topics and
# replies under forum zero. 3.3 viewforum.php queries permitted forums.
legacy = engine == "phpbb30"
home = legacy ? 0 : 4
topic_state = legacy ? :topic_approved : :topic_visibility
post_state = legacy ? :post_approved : :post_visibility
stamp = Time.now.to_i - 3600
member = nil
topic = lambda do |id, forum, kind, title, first, visible: 1, locked: 0, moved: 0|
  db.insert("topics", topic_id: id, forum_id: forum, topic_type: kind, topic_title: title,
    topic_time: stamp, topic_status: locked, topic_moved_id: moved, topic_poster: member,
    topic_first_post_id: first, topic_last_post_id: first, topic_state => visible)
end
post = lambda do |id, tid, forum, body, visible: 1|
  db.insert("posts", post_id: id, topic_id: tid, forum_id: forum, poster_id: member, post_time: stamp + id,
    post_subject: "Synthetic announcement", post_text: body, post_state => visible)
end
db.snapshot(write: true, commit: true) do
  db.insert("forums", forum_id: 4, forum_type: 1, forum_name: "Local news",
    forum_parents: "", forum_desc: "", forum_rules: "")
  accounts = BoardMove::NativeAccounts.new(db, engine, "cafefeed1234")
  accounts.add("id" => 1, "name" => "Publisher", "time" => stamp)
  member = accounts.ids.fetch(1)
  db.update("users", "user_id", member, user_type: 0)
  topic.call(101, home, 3, "Meetings &amp; notices", 1000, locked: 1)
  # A single topic crosses the 250-post SQL page boundary.
  (1000..1251).each { |id| post.call(id, 101, home, "Notice &amp; reply #{id}") }
  db.update("topics", "topic_id", 101, topic_last_post_id: 1251)
  db.insert("bookmarks", topic_id: 101, user_id: member)
  topic.call(102, 4, 2, "Local announcement", 1300)
  post.call(1300, 102, 4, "Local only")
  topic.call(103, 0, 0, "Withheld ordinary orphan", 1301)
  post.call(1301, 103, 0, "Withheld orphan")
  topic.call(104, home, 3, "Withheld unapproved topic", 1302, visible: 0)
  post.call(1302, 104, home, "Withheld topic reply")
  topic.call(105, home, 3, "Withheld empty global", 1303)
  post.call(1303, 105, home, "Withheld unapproved first post", visible: 0)
  topic.call(106, 4, 3, "Withheld shadow", 1304, locked: 2, moved: 101)
  post.call(1304, 106, 4, "Withheld shadow reply")
  post.call(1305, 101, home, "Withheld hidden reply", visible: 0)
  post.call(1306, 101, legacy ? 4 : 0, "Withheld wrong forum")
  post.call(1307, 999, 0, "Withheld missing topic")
  topic.call(107, 0, 2, "Withheld local announcement", 1308)
  post.call(1308, 107, 0, "Withheld local announcement")
  unless legacy
    topic.call(108, 0, 3, "Withheld modern orphan", 1309)
    post.call(1309, 108, 0, "Withheld modern orphan")
  end
end

content, records = export(engine)
synthetic = 2**32
expected_forums = legacy ? [4, synthetic] : [4]
forums = content.select { |row| row["type"] == "forum" }
raise "Unexpected forums" unless forums.map { |row| row.fetch("id") } == expected_forums
branches = records.fetch("branch")
raise "Unreviewed forum" unless branches.map { |row| row.fetch("id") }.sort == expected_forums &&
  branches.all? { |row| row["access"] == "review" }
if legacy
  branch = branches.find { |row| row["id"] == synthetic }
  raise "Missing review branch" unless branch.values_at("parent", "section") == [0, 0] && forums.last["name"] == "Global announcements"
  raise "Missing audience review" unless records.fetch("issue").any? { |row| row.values_at("kind", "id") == ["forum", synthetic] }
end
topics, bodies = {}, Hash.new { |hash, key| hash[key] = [] }
current_forum = current_topic = nil
content.each do |row|
  case row["type"]
  when "forum" then current_forum = row.fetch("id")
  when "topic"
    current_topic = row.fetch("id")
    raise "Duplicate topic" if topics.key?(current_topic)
    topics[current_topic] = [current_forum, *row.values_at("title", "pinned", "locked")]
  when "post"
    raise "Post attribution or timestamp lost" unless row.values_at("author", "name", "time") == [member, "Publisher", stamp + row["id"]]
    bodies[current_topic] << row.values_at("id", "body")
  end
end
raise "Topics or flags changed" unless topics == {
  101 => [legacy ? synthetic : 4, "Meetings & notices", true, true], 102 => [4, "Local announcement", true, false]
}
raise "Missing or unexpected replies" unless bodies == {
  101 => (1000..1251).map { |id| [id, "Notice & reply #{id}"] }, 102 => [[1300, "Local only"]]
}
raise "Wrong board pin" unless records.fetch("board_pin").map { |row| row["topic"] } == [101]
raise "Moved link lost" unless records.fetch("topic_alias").map { |row| row.values_at("old_id", "topic") } == [[106, 101]]
raise "Bookmark lost" unless records.fetch("follow").map { |row| row.values_at("kind", "topic", "member") } == [["bookmark", 101, member]]

# No eligible global topic means no review forum, link or pin.
db.snapshot(write: true, commit: true) { db.update("topics", "topic_id", 101, topic_state => 0) }
content, records = export(engine)
raise "Stale pin or alias" unless (records.keys & %w[board_pin topic_alias follow]).empty?
raise "Orphan review branch" unless records.fetch("branch").map { |row| row["id"] } == [4] &&
  content.map { |row| row["id"] } == [4, 102, 1300]
connection.close
puts "#{engine}: global review scope, public topics, 252 replies, alias, bookmark, hidden and orphan exclusions passed"
