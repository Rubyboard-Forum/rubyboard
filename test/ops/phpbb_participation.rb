#!/usr/bin/env ruby
# Standalone test. Needs a socket-only server with empty scratch space.
# DISPOSABLE_TEST=yes TEMPLATE_PREFIX=phpbb_ ruby test/ops/phpbb_participation.rb
require "trilogy"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_participation"

socket, template = ENV.fetch("DB_SOCKET"), ENV.fetch("TEMPLATE_PREFIX")
abort "Use a disposable local phpBB database" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(socket) && /\A[a-zA-Z0-9_]{1,32}\z/.match?(template)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use an isolated lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
prefix = "testmarker#{SecureRandom.hex(6)}_"
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

def reject
  yield
  raise "Unexpectedly accepted a conflicting marker"
rescue BoardMove::Invalid
end

created = []
begin
  %w[config topics_posted].each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  db.query("CREATE TABLE {prefix}posts (topic_id INT, poster_id INT) ENGINE=InnoDB")
  created << "posts"
  db = BoardTransfer::Database.new(connection, prefix)
  db.insert("config", config_name: "load_db_track", config_value: "1")
  db.insert("topics_posted", user_id: 2, topic_id: 5, topic_posted: 1)
  db.query("INSERT INTO {prefix}posts VALUES (5,2),(22,7),(22,1),(24,7),(24,7),(24,8),(25,1)")
  read = -> { db.query("SELECT user_id,topic_id,topic_posted FROM {prefix}topics_posted ORDER BY 1,2").rows }
  initial = [[2,5,1]]
  expected = initial + [[7,22,1],[7,24,1],[8,24,1]]
  write = lambda do |commit: false, size: 6|
    db.snapshot(write: true, commit: commit) do
      BoardMove::PhpbbParticipation.new(db).rebuild(topic_ids: [22,24,25], user_ids: [7,8], post_count: size)
    end
  end
  raise "Wrong rehearsal" unless write.call == { state: "enabled", pairs: 3 } && read.call == initial
  reject { write.call(size: 5) }
  db.query("UPDATE {prefix}config SET config_value='0'")
  raise "Tracking disabled" unless write.call(commit: true) == { state: "disabled", pairs: 0 } && read.call == initial
  db.query("UPDATE {prefix}config SET config_value='1'")
  [[3,24],[7,4]].each do |user, topic|
    db.insert("topics_posted", user_id: user, topic_id: topic, topic_posted: 1)
    reject { write.call(commit: true) }
    raise "Overwrote stale markers" unless read.call.size == 2
    db.query("DELETE FROM {prefix}topics_posted WHERE user_id=#{user} AND topic_id=#{topic}")
  end
  raise "Failed read-back" unless write.call(commit: true)[:pairs] == 3 && read.call == expected
  reject { write.call(commit: true) }
  raise "Replay changed markers" unless read.call == expected
  puts "phpBB participation passed. Repeated posts, separate authors, guest, tracking off, stale IDs, rollback, replay and exact read-back."
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
