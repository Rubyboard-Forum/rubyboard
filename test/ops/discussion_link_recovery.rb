#!/usr/bin/env ruby
# Run after test/ops/forum_move.rb with CHECK_OLD_LINKS=yes and
# CHECK_HISTORY=yes on a synthetic fixture. No permanent native writes.
# Export DB_SOCKET, DB_NAME, DB_USER, PREFIX and HISTORY_KEY_FILE.
#   DISPOSABLE_TEST=yes ruby test/ops/discussion_link_recovery.rb smf21
require "set"
require "json"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"
require_relative "../../lib/board_move/native_discussion_links"

abort "Choose a disposable forum_move fixture" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated prefix and a local socket" unless /\A[A-Za-z0-9_]{1,34}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
key = BoardMove::HistoryCipher.load!(ENV.fetch("HISTORY_KEY_FILE"))

class DiscussionLinkRows
  attr_reader :result

  def initialize
    @result = {}
  end

  def add(kind, **row)
    raise "Unexpected or repeated discussion link" unless BoardMove::DiscussionLink::KINDS.include?(kind) && !@result.key?(kind)
    @result[kind] = row.transform_keys(&:to_s)
  end
end

def check(value, error)
  raise error unless value
end

columns = case engine
when "mybb18"
  { "forum" => %w[forums fid name], "topic" => %w[threads tid dateline sticky subject], "post" => %w[posts pid dateline subject] }
when "smf20", "smf21"
  { "forum" => %w[boards id_board name], "topic" => %w[topics id_topic id_member_started is_sticky], "post" => %w[messages id_msg poster_time subject] }
else
  { "forum" => %w[forums forum_id forum_name], "topic" => %w[topics topic_id topic_time topic_type topic_title], "post" => %w[posts post_id post_time post_subject] }
end

db.require_transactional!(columns.values.map(&:first))
saved = []
db.snapshot do
  BoardMove::NativeHistoryStore.new(db, engine, key).read do |row|
    next unless row.fetch("kind") == "discussion_link"
    check(row.fetch("engine") == engine, "Unexpected protected discussion link engine")
    saved << row
  end
end
by_type = saved.to_h { |row| [row.dig("data", "type"), row] }
check(saved.size == 4 && by_type.keys.sort == BoardMove::DiscussionLink::KINDS.sort, "Missing or ambiguous protected discussion links")
forum, topic, post = %w[forum topic post].map { |kind| by_type.fetch("#{kind}_alias").fetch(kind) }
check(by_type.fetch("board_pin").fetch("topic") == topic, "Board pin attached to wrong topic")
original = {
  "forum_alias" => { "forum" => forum, "old_id" => 12, "source" => "camera" },
  "topic_alias" => { "topic" => topic, "old_id" => 723, "source" => "camera" },
  "post_alias" => { "post" => post, "old_id" => 801, "source" => "camera" },
  "board_pin" => { "topic" => topic }
}

# Read the exact native rows that support protected identities. Check they
# remain completely unchanged before and after each transactional scenario.
select = ->(kind, id) do
  table, pk, = columns.fetch(kind)
  db.query("SELECT * FROM {prefix}#{table} WHERE #{pk}=#{id}").rows
end
identities = { "forum" => forum, "topic" => topic, "post" => post }
before = identities.to_h { |kind, id| [kind, select.call(kind, id)] }
check(before.values.all?(&:one?), "Original native fixture identity missing")

read = lambda do |excluded: nil, native_pins: Set.new|
  rows, issues = DiscussionLinkRows.new, []
  sets = identities.to_h { |kind, id| [kind.to_sym, kind == excluded ? Set.new : Set.new([id])] }
  BoardMove::NativeDiscussionLinks.new(db, engine, issue: ->(*args) { issues << args }).export(rows,
    saved: saved, forums: sets.fetch(:forum), topics: sets.fetch(:topic), posts: sets.fetch(:post), native_pins: native_pins)
  [rows.result, issues.sort]
end
warning = "Original target changed, disappeared or was unpinned. Check the old link"
baseline = [original, []]
check(read.call == baseline, "Direct protected discussion links changed")

update = ->(kind, id, fields) do
  table, pk, = columns.fetch(kind)
  changed = db.update(table, pk, id, fields)
  check(changed.affected_rows == 1, "Expected one native identity change")
end
assert_omission = ->(result, lost) do
  expected_issues = lost.map do |type|
    kind = BoardMove::DiscussionLink::TARGETS.fetch(type)
    [type, identities.fetch(kind), warning]
  end.sort
  check(result == [original.except(*lost), expected_issues], "Stale link retained, unaffected link lost or unexpected warning")
end
restore = -> do
  check(read.call == baseline, "Rollback did not restore original links")
  check(identities.to_h { |kind, id| [kind, select.call(kind, id)] } == before, "Native fixture changed after rollback")
end

# SMF stores a topic's subject on its first post, not the topics table.
# Other engines store the thread/topic title on the native topic row.
db.snapshot(write: true, commit: false) do
  if engine.start_with?("smf")
    topic_table, topic_pk, = columns.fetch("topic")
    first = db.query("SELECT id_first_msg FROM {prefix}#{topic_table} WHERE #{topic_pk}=#{topic}").rows.dig(0, 0)
    check(first == post, "Fixture alias must point to the topic's first post")
    update.call("post", first, "subject" => "Changed public title")
  else
    _, _, _, _, subject = columns.fetch("topic")
    update.call("topic", topic, subject => "Changed public title")
  end
  check(read.call == baseline, "An edited topic title invalidated a live old link")
end
restore.call

# A board-wide announcement is held as a local sticky. Unpinning removes
# its status even though both the older link and its local target remain.
db.snapshot(write: true, commit: false) do
  _, _, _, pin, = columns.fetch("topic")
  update.call("topic", topic, pin => 0)
  assert_omission.call(read.call, ["board_pin"])
end
restore.call

# Simulate a replaced native identity, then an excluded target. Both must
# lose the corresponding protected records without disrupting other links.
identities.each do |kind, id|
  lost = ["#{kind}_alias"]
  lost << "board_pin" if kind == "topic"
  db.snapshot(write: true, commit: false) do
    table, pk, identity_column, = columns.fetch(kind)
    value = db.query("SELECT #{identity_column} FROM {prefix}#{table} WHERE #{pk}=#{id}").rows.dig(0, 0)
    replacement = value.is_a?(Integer) ? (value == 0 ? 1 : value - 1) : "Replacement fixture"
    update.call(kind, id, identity_column => replacement)
    assert_omission.call(read.call, lost)
  end
  restore.call
  db.snapshot do
    assert_omission.call(read.call(excluded: kind), lost)
  end
  restore.call
end

# The source independently discovers native board-wide announcements.
# phpBB can promote a held sticky; its native record then replaces the
# protected pin, while unrelated aliases remain valid and warning-free.
if engine.start_with?("phpbb")
  db.snapshot(write: true, commit: false) do
    update.call("topic", topic, "topic_type" => 3)
    check(read.call(native_pins: Set.new([topic])) == [original.except("board_pin"), []], "Native board pin was duplicated or lost its alias")
  end
  restore.call
end

connection.close
puts "#{engine}: protected aliases and board pin, title change, unpinning, replaced and excluded forum/topic/post identities, unaffected links, warnings and rollback passed"
