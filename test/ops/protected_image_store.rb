#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX=imagetest<unused>_.
# DISPOSABLE_TEST=yes ruby test/ops/protected_image_store.rb
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

abort "Use a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes"
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a fresh imagetest prefix and local socket" unless /\Aimagetest[a-z0-9]{1,20}_\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

def rejected
  yield
  raise "Expected a rejected image history operation"
rescue BoardMove::Invalid
  nil
end

engine = "mybb18"
cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
format = BoardMove::ProtectedImage
build = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
origin = SecureRandom.hex(16)
data = Random.new(42).bytes(format::MAX_BYTES)
parts = data.bytesize.ceildiv(format::PART_BYTES)
raise "Expected to cross database pages" if parts <= BoardMove::NativeHistoryStore::PAGE
fields = { engine: engine, origin: origin, rendered: "b" * 64, binding: "c" * 64, id: 8 }
image = format.each_record(**fields, kind: "image", owner: 501, bytes: data)
avatar = format.each_record(**fields, kind: "avatar", owner: 8, bytes: "avatar")
evidence = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "reports", "id" => 1,
  "time" => 2, "expires" => 3, "data" => { "note" => "Expired fixture" } }, engine: "rubyboard", origin: origin)
created = []
begin
  db.query("CREATE TABLE {prefix}users (id INT PRIMARY KEY) ENGINE=InnoDB")
  created << "users"
  build.call.prepare!
  created << BoardMove::NativeHistoryStore::TABLE
  db = BoardTransfer::Database.new(connection, prefix)
  raw = -> { db.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows }
  empty = raw.call
  rejected do
    db.snapshot(write: true, commit: true) do
      store = build.call.read(writing: true)
      store.append(image.first)
      store.finish
    end
  end
  raise "Incomplete write survived rollback" unless empty == raw.call
  db.snapshot(write: true, commit: true) do
    store = build.call.read(writing: true)
    store.append(evidence)
    image.each { |row| store.append(row) }
    avatar.each { |row| store.append(row) }
    store.finish
  end

  original = raw.call
  verify = lambda do |expect|
    headers, meta = [], []
    store = build.call
    rejected { store.image_records(1, 1).to_a }
    db.snapshot do
      store.read do |row|
        meta << row if row["kind"] == "evidence"
        headers << [store.count, row] if row["kind"] == format::HEAD
      end
      actual = headers.map do |seq, head|
        count = head.dig("data", "parts")
        restored = format.each_image(store.image_records(seq, count)).to_a
        kind = head.dig("data", "kind")
        raise "Wrong image range" unless restored == [[head, kind == "image" ? data : "avatar"]]
        kind
      end
      raise "Unexpected image selection" unless actual == expect
      raise "Image removal pruned unrelated expired evidence" unless meta == [evidence]
      [[1, 1], [0, 1], [1, 0], [1, 99], [2, parts - 1], [3, 1], [store.count, 1]].each do |first, n|
        rejected { store.image_records(first, n).to_a }
      end
    end
    rejected { store.image_records(2, parts).to_a }
    store
  end
  previous = verify.call(%w[image avatar])
  outside = build.call.read
  db.snapshot { rejected { outside.image_records(2, parts).to_a } }
  rejected do
    db.snapshot(write: true) do
      db.update("rubyboard_history", "seq", parts + 2, entry: "corrupt")
      previous.image_records(2, parts).to_a
    end
  end
  raise "Rollback changed the archive" unless original == raw.call

  remove = ->(kind, id, apply = nil) { build.call.remove_image_originals(kind: kind, id: id, apply: apply) }
  [["image", nil], [nil, 8], ["avatar", 0], ["image", "8"], ["other", 8]].each do |kind, id|
    rejected { remove.call(kind, id) }
  end
  count, digest = remove.call("image", 8)
  raise "Wrong number of image records" unless count == parts + 1
  rejected { remove.call("avatar", 8, digest) }
  rejected { remove.call(nil, nil, digest) }
  rejected { build.call.prune(apply: digest) }
  raise "Dry run or wrong selector committed" unless raw.call == original
  remove.call("image", 8, digest)
  rejected { remove.call("image", 8, digest) }
  db.snapshot { rejected { previous.image_records(2, 1).to_a } }
  verify.call(%w[avatar])
  all_count, all_approval = remove.call(nil, nil)
  one_count, one_approval = remove.call("avatar", 8)
  raise "Equivalent row selections reused approval" unless all_count == 2 && one_count == 2 && one_approval != all_approval
  rejected { remove.call("avatar", 8, all_approval) }
  remove.call(nil, nil, all_approval)
  verify.call([])
  expired, approval = build.call.prune
  raise "Expected exactly one unrelated expired row" unless expired == 1
  build.call.prune(apply: approval)
  raise "Pruned history unreadable" unless build.call.read.count.zero?
  puts "Image history passed: full-size paging, range checks, rollback, scoped erasure, approval replay and separate expiry."
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
