#!/usr/bin/env ruby
# Seed a disposable, empty SMF 1.1 or 2.0 forum using its native fields.
# Run outside Rails using the same connection options as bin/forum-bridge.
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"

abort "Set DISPOSABLE_TEST=yes for a test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Specify smf11 or smf20" unless %w[smf11 smf20].include?(engine)
forum = Integer(ENV.fetch("TEST_FORUM"), 10)
abort "Expected a positive forum ID" unless forum.positive?
socket = ENV.fetch("DB_SOCKET")
abort "Use an absolute local socket path" unless socket.start_with?("/") && File.socket?(socket)
password = File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: password, encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX", "smf_"))
legacy = engine == "smf11"
board_key = legacy ? "ID_BOARD" : "id_board"
abort "Missing test board" if db.query("SELECT 1 FROM {prefix}boards WHERE #{board_key}=#{forum}").rows.empty?
abort "Use an empty test board" unless %w[topics messages].all? do |table|
  db.query("SELECT 1 FROM {prefix}#{table} WHERE #{board_key}=#{forum}").rows.empty?
end

def seed(db, legacy, forum, title, messages, approved: 1, moved: false)
  fields = legacy ? { ID_BOARD: forum, isSticky: 1, locked: 1 } :
    { id_board: forum, is_sticky: 1, locked: 1, approved: approved }
  topic = db.insert("topics", fields)
  ids = messages.map.with_index do |(body, visible), index|
    fields = legacy ? { ID_TOPIC: topic, ID_BOARD: forum, posterTime: 123 + index, posterName: "Native &amp; Guest",
      posterEmail: "", posterIP: "", modifiedName: "", smileysEnabled: 0 } :
      { id_topic: topic, id_board: forum, poster_time: 123 + index, poster_name: "Native &amp; Guest",
        smileys_enabled: 0, approved: visible }
    db.insert("messages", fields.merge(subject: title, body: body, icon: moved ? "moved" : "xx"))
  end
  key = legacy ? "ID_TOPIC" : "id_topic"
  fields = legacy ? { ID_FIRST_MSG: ids.first, ID_LAST_MSG: ids.last, numReplies: ids.size - 1 } :
    { id_first_msg: ids.first, id_last_msg: ids.last, num_replies: ids.size - 1 }
  db.update("topics", key, topic, fields)
end

seed(db, legacy, forum, "Visible &amp; native", [["Café <br> &amp; &lt;b&gt;", 1],
  ["Second approved reply", 1]] + (legacy ? [] : [["Hidden reply", 0]]))
seed(db, legacy, forum, "Moved topic", [["Moved destination", 1]], moved: true)
unless legacy
  seed(db, legacy, forum, "Unapproved topic", [["Hidden topic", 1]], approved: 0)
  seed(db, legacy, forum, "Unapproved first post", [["Hidden initial message", 0], ["Hidden thread reply", 1]])
end

Dir.mktmpdir("smf-native-visibility") do |dir|
  file = File.join(dir, "native.jsonl")
  BoardTransfer::Source.new(db, engine).read(file, ids: [forum])
  rows = []
  BoardTransfer::Reader.new(file).each { |row| rows << row.except("id") }
  expected = [
    { "type" => "topic", "title" => "Visible & native", "pinned" => true, "locked" => true },
    { "type" => "post", "name" => "Native & Guest", "author" => 0, "time" => 123, "body" => "Café \n & <b>" },
    { "type" => "post", "name" => "Native & Guest", "author" => 0, "time" => 124, "body" => "Second approved reply" }
  ]
  raise "Native visibility or text changed" unless rows.drop(1) == expected
end
connection.close
puts "#{engine} passed native visibility and moved-topic checks"
