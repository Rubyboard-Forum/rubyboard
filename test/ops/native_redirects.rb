#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX for fresh synthetic tables.
# TEMPLATE_PREFIX refers to a disposable stock installation on that socket.
# Copies only table definitions. All test rows roll back.
#   DISPOSABLE_TEST=yes ruby test/ops/native_redirects.rb phpbb33
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_redirects"

engine = ARGV.fetch(0)
abort "Choose a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(engine)
prefix, template = ENV.fetch("PREFIX"), ENV.fetch("TEMPLATE_PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use an unused prefix and a local socket" unless [prefix, template].all? { |s| /\A[A-Za-z0-9_]{1,34}\z/.match?(s) } &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
abort "Use a fresh prefix" unless db.table_names.empty?
php = engine.start_with?("phpbb")
mybb = engine == "mybb18"
tables = if php
  %w[forums topics]
elsif mybb
  %w[forums threads]
else
  %w[boards topics messages settings]
end
tables.each do |table|
  db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
  db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
end

class RedirectRows
  attr_reader :links, :queries

  def initialize(db)
    @db, @links, @queries = db, {}, 0
  end

  def query(sql)
    raise "Unexpected data access" unless sql.lstrip.start_with?("SELECT ") &&
      !sql.match?(/SELECT \*|\b(?:body|subject|topic_title|post_text|permissions|notes)\b/i)
    @queries += 1
    @db.query(sql)
  end

  def add(kind, old_id:, topic:)
    raise "Unexpected or repeated alias" if kind != "topic_alias" || @links.key?(old_id)
    @links[old_id] = topic
  end
end

def verify(db, engine, expected, missing)
  rows = RedirectRows.new(db)
  issues = {}
  report = lambda do |kind, id, reason|
    raise "Unexpected issue" unless kind == "topic_alias" && id.is_a?(Integer) &&
      !issues.key?(id) && reason.is_a?(String) && !reason.match?(/\d|Secret/)
    issues[id] = reason
  end
  included = Set[10, 20, 42].freeze
  BoardMove::NativeRedirects.new(rows, engine, issue: report).export(rows, topics: included)
  raise "Alias count mismatch: #{rows.links.size}/#{expected.size}" unless rows.links == expected
  raise "Incorrect redirect omissions: #{issues.keys - missing}, #{missing - issues.keys}" unless issues.keys.sort == missing.sort
  raise "Unbatched alias queries" if rows.queries > 20
  raise "Read editable move text" if engine == "smf20" && rows.queries.positive?
end

reduced = false
forum = lambda do |id, hidden: false|
  if php
    db.insert("forums", forum_id: id, forum_type: hidden ? 2 : 1, forum_parents: "", forum_desc: "", forum_rules: "")
  elsif mybb
    db.insert("forums", fid: id, type: "f", active: hidden ? 0 : 1, description: "", parentlist: "", rules: "", linkto: "")
  else
    db.insert("boards", id_board: id, description: "", redirect: hidden ? "other" : "")
  end
end
add = lambda do |id, target, board: 1, visible: 1, expires: 0, status: 2, first: 1|
  if php
    approval = engine == "phpbb30" ? :topic_approved : :topic_visibility
    flags = reduced ? {} : { topic_status: target ? status : 0 }
    db.insert("topics", topic_id: id, forum_id: board, approval => visible, topic_moved_id: target || 0, **flags)
  elsif mybb
    flags = reduced ? {} : { deletetime: expires }
    db.insert("threads", tid: id, fid: board, closed: target ? "moved|#{target}" : "", visible: visible, notes: "", **flags)
  else
    flags = engine == "smf20" ? {} : { id_redirect_topic: target || 0 }
    flags[:redirect_expires] = expires unless reduced || engine == "smf20"
    db.insert("topics", id_topic: id, id_board: board, id_first_msg: id, id_last_msg: id, approved: visible, **flags)
    db.insert("messages", id_msg: id, id_board: board, id_topic: id, approved: first, icon: target ? "moved" : "xx",
      body: "Secret editable [iurl]https://example.invalid/?topic=10.0[/iurl]")
  end
end

db.snapshot(write: true) do
  forum.call(1)
  forum.call(2)
  forum.call(3, hidden: true)
  add.call(10, nil, board: 2)
  add.call(20, nil)
  add.call(21, nil, visible: 0)
  add.call(22, nil) # Visible but not in this transfer.
  add.call(30, 10)
  add.call(31, 30)
  add.call(32, 31)
  add.call(33, 20)
  if engine == "smf20"
    verify(db, engine, {}, [])
    next
  end
  expected = { 30 => 10, 31 => 10, 32 => 10, 33 => 20 }
  add.call(40, 40)
  add.call(41, 987654)
  add.call(42, 10) # Already occupied by a normal exported topic.
  add.call(43, 42)
  add.call(44, 45)
  add.call(45, 44)
  add.call(46, 44)
  add.call(47, 21)
  add.call(48, 22)
  add.call(49, 10, visible: 0)
  add.call(50, 49)
  add.call(51, 10, board: 3)
  add.call(52, 10, board: 99)
  missing = (40..52).to_a
  if php
    add.call(53, 10, status: 0)
    add.call(54, 0)
    missing.concat([53, 54])
  else
    add.call(53, 10, expires: Time.now.to_i - 60)
    add.call(54, 10, expires: Time.now.to_i + 3600)
    add.call(55, 54)
    missing.concat([53, 54, 55])
    if mybb
      ["010", "10|20", "10extra", "-10", "0", " 10", "", "1_0", "4294967296"].each_with_index do |token, i|
        add.call(60 + i, token)
        missing << 60 + i
      end
    else
      forum.call(4)
      db.insert("settings", variable: "recycle_board", value: "4")
      add.call(60, 10, board: 4)
      add.call(61, 10, first: 0)
      missing.concat([60, 61])
    end
  end
  (100..650).each do |id|
    add.call(id, id == 650 ? 20 : id + 1)
    expected[id] = 20
  end
  verify(db, engine, expected, missing)
end
unless engine == "smf20"
  reduced = true
  table, marker = if php
    %w[topics topic_status]
  elsif mybb
    %w[threads deletetime]
  else
    %w[topics redirect_expires]
  end
  db.query("ALTER TABLE {prefix}#{table} DROP COLUMN #{marker}")
  db.snapshot(write: true) do
    forum.call(1)
    add.call(10, nil)
    add.call(11, 10)
    verify(db, engine, { 11 => 10 }, [])
  end
end
tables.each { |table| raise "Unexpected retained row" if db.query("SELECT 1 FROM {prefix}#{table} LIMIT 1").rows.any? }
connection.close
puts "#{engine}: moved topic handling passed"
