#!/usr/bin/env ruby
# Standalone encrypted-store checks on a new, empty prefix. Does not
# require a PHP installation or change any other prefix.
require "trilogy"
require "tmpdir"
require "open3"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

abort "Use a disposable database" unless ENV["DISPOSABLE_TEST"] == "yes"
prefix = ENV.fetch("PREFIX")
abort "Choose an unused test prefix beginning with histtest" unless /\Ahisttest[a-z0-9]+_\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?
db.query("CREATE TABLE {prefix}users (id INT PRIMARY KEY) ENGINE=InnoDB")

def rejected
  yield
  raise "Expected rejected history"
rescue BoardTransfer::Invalid
end

Dir.mktmpdir("history-store") do |dir|
  path = File.realpath(dir)
  key = File.join(path, "key")
  wrong = File.join(path, "wrong")
  [key, wrong].each { |file| BoardMove::HistoryCipher.generate(file) }
  cli = lambda do |verb, file = key, apply: nil, reject: false|
    env = { "OFFLINE_COPY" => "yes", "APPLY" => apply, "MEDIA_ROOT" => nil }
    text, err, status = Open3.capture3(env, File.expand_path("../../bin/forum-move", __dir__), verb, "mybb18", file)
    raise "Unexpected command result #{verb}: #{err}" unless status.success? != reject
    raise "Plaintext in diagnostics" if (text + err).include?("Historical witness")
    text
  end
  cli.call("prepare-history")
  cli.call("prepare-history", reject: true)
  cli.call("check-history", wrong, reject: true)
  db = BoardTransfer::Database.new(connection, prefix)
  build = -> { BoardMove::NativeHistoryStore.new(db, "mybb18", BoardMove::HistoryCipher.load!(key)) }
  origin = SecureRandom.hex(16)
  now = Time.now.to_i
  rows = (1..126).map do |id|
    data = { "kind" => "evidence", "id" => id, "table" => "report_evidences", "time" => now - 60,
      "expires" => id.odd? ? now - 1 : now + 86_400, "data" => { "body" => "Historical witness #{id} <tag>" } }
    BoardMove::HistoryRecord.build(data, engine: "rubyboard", origin: origin)
  end
  db.snapshot(write: true, commit: true) do
    store = build.call.read(writing: true)
    rows.each { |row| store.append(row) }
    store.finish
  end
  db.snapshot(write: true) do
    store = build.call.read(writing: true)
    rejected { store.append(rows.first) }
  end
  select = -> { db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows }
  original = select.call
  raise "Plaintext at rest" if original.inspect.include?("Historical witness")
  raise "Incorrect counts" unless JSON.parse(cli.call("check-history"))["history"] == { "evidence" => 63, "expired" => 63 }
  [1, 50, 126].each do |id|
    db.snapshot(write: true) do
      db.query("DELETE FROM {prefix}rubyboard_history WHERE seq=#{id}")
      rejected { build.call.read }
    end
  end
  db.snapshot(write: true) do
    db.update("rubyboard_history", "seq", 52, entry: original[51][1])
    rejected { build.call.read }
  end
  reviewed = cli.call("prune-history")[/APPLY=([0-9a-f]{64})/, 1] or raise "No trial digest"
  raise "Trial changed history" unless original == select.call
  cli.call("prune-history", apply: "bad", reject: true)
  raise "Wrong approval changed history" unless original == select.call
  cli.call("prune-history", apply: reviewed)
  cli.call("prune-history", apply: reviewed, reject: true)
  retained = []
  db.snapshot { build.call.read { |r| retained << r } }
  raise "Prune lost unrelated data" unless retained == rows.select { |r| r["id"].even? }
  raise "Unexpected native row count" unless select.call.size == 64
  puts "Protected history passed 126 records, tamper detection, trial, rejected approval, expiry and exact retention."
end
connection.close
