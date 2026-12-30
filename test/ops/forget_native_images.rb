#!/usr/bin/env ruby
# Set DB_SOCKET, DB_NAME and DB_USER for a socket-only disposable MariaDB.
# DISPOSABLE_TEST=yes PREFIX=forgettest<unused>_ ruby test/ops/forget_native_images.rb
require "open3"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

abort "Use a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes"
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Choose a fresh forgettest prefix on a local socket" unless /\Aforgettest[a-z0-9]{1,20}_\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

engine = "mybb18"
cli = File.expand_path("../../bin/forum-move", __dir__)
created = []
begin
  db.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, avatar VARCHAR(80)) ENGINE=InnoDB")
  created << "users"
  db.insert("users", uid: 8, avatar: "Synthetic rendered avatar")
  account = -> { db.query("SELECT uid,avatar FROM {prefix}users").rows }
  original_account = account.call
  Dir.mktmpdir("forget-native-images") do |dir|
    key = File.join(File.realpath(dir), "key")
    BoardMove::HistoryCipher.generate(key)
    run = lambda do |verb, selector: nil, apply: nil, offline: "yes", reject: nil|
      env = { "OFFLINE_COPY" => offline, "IMAGE_ORIGINAL" => selector, "APPLY" => apply,
        "MEDIA_ROOT" => nil, "HISTORY_KEY_FILE" => nil }
      out, err, status = Open3.capture3(env, cli, verb, engine, key)
      raise "Sensitive command output" if (out + err).match?(/Synthetic|#{Regexp.escape(key)}/)
      if reject
        raise "Expected a specific refusal for #{verb}" unless !status.success? && out.empty? && err.match?(reject)
      else
        raise "Unexpected command failure for #{verb}" unless status.success? && err.empty?
      end
      out
    end
    run.call("prepare-history")
    created << BoardMove::NativeHistoryStore::TABLE
    db = BoardTransfer::Database.new(connection, prefix)
    cipher = BoardMove::HistoryCipher.load!(key)
    build = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
    fingerprint = -> { db.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows }

    fields = { engine: engine, origin: SecureRandom.hex(16), rendered: "b" * 64, binding: "c" * 64 }
    format = BoardMove::ProtectedImage
    image = format.each_record(**fields, kind: "image", id: 8, owner: 501,
      bytes: Random.new(25).bytes(format::PART_BYTES + 1)).to_a
    avatar = format.each_record(**fields, kind: "avatar", id: 8, owner: 8, bytes: "Synthetic avatar").to_a
    other = format.each_record(**fields, kind: "image", id: 9, owner: 501, bytes: "Synthetic image").to_a
    evidence = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "reports", "id" => 8,
      "time" => 2, "expires" => 3, "data" => { "note" => "Synthetic expired evidence" } },
      engine: "rubyboard", origin: SecureRandom.hex(16))
    file = { "id" => 8, "mail" => 81, "name" => "Synthetic private file", "released" => false }
    private_file = BoardMove::ProtectedMailFile.each_record(file, engine: engine, origin: SecureRandom.hex(16),
      sender: 8, bytes: "Synthetic private bytes", binding: "{}", expires: Time.now.to_i + 3600).to_a
    original = [evidence] + image + private_file + avatar + other
    db.snapshot(write: true, commit: true) do
      store = build.call.read(writing: true)
      original.each { |row| store.append(row) }
      store.finish
    end

    verify = lambda do |expected|
      counts = expected.map { |row| BoardMove::HistoryRecord.expired?(row) ? "expired" : row.fetch("kind") }.tally
      raise "Incorrect CLI counts" unless JSON.parse(run.call("check-history")) == { "history" => counts }
      rows = []
      db.snapshot { build.call.read { |row| rows << row } }
      raise "Unexpected history content or order" unless rows == expected
      raise "Native rendered avatar changed" unless account.call == original_account
    end
    rehearse = lambda do |selector, count|
      before = fingerprint.call
      out = run.call("forget-images", selector: selector)
      raise "Trial changed sealed history" unless before == fingerprint.call
      raise "Incorrect trial count" unless JSON.parse(out.lines.first) == { "original_records" => count }
      out[/Rolled back\..*APPLY=([a-f0-9]{64})\s*\z/, 1] || raise("Missing erasure approval")
    end
    refuse = lambda do |selector, reason, **options|
      before = fingerprint.call
      run.call("forget-images", selector: selector, reject: reason, **options)
      raise "Refusal changed sealed history" unless fingerprint.call == before
    end
    commit = lambda do |selector, approval, count|
      out = run.call("forget-images", selector: selector, apply: approval)
      raise "Incorrect removal count" unless JSON.parse(out.lines.first) == { "original_records" => count }
      raise "Missing confirmation" unless out.include?("Selected originals removed.") && !out.include?("APPLY=")
    end

    verify.call(original)
    refuse.call("all", /OFFLINE_COPY=yes/, offline: nil)
    [nil, "", "image", "avatar:0", "image:08", "post:8", "avatar:-1", "all ", "image:#{2**63}"].each do |bad|
      refuse.call(bad, /IMAGE_ORIGINAL/)
    end
    approval = rehearse.call("image:8", image.length)
    stale = rehearse.call("avatar:8", avatar.length)
    rehearse.call("image:10", 0)
    refuse.call("image:8", /OFFLINE_COPY=yes/, offline: nil, apply: approval)
    refuse.call("image:8", /Rehearse again/, apply: "0" * 64)
    refuse.call("avatar:8", /Rehearse again/, apply: approval)
    refuse.call("all", /Rehearse again/, apply: approval)
    verify.call(original)
    commit.call("image:8", approval, image.length)
    verify.call([evidence] + private_file + avatar + other)
    refuse.call("image:8", /Rehearse again/, apply: approval)
    refuse.call("avatar:8", /Rehearse again/, apply: stale)
    remaining = avatar.length + other.length
    all = rehearse.call("all", remaining)
    commit.call("all", all, remaining)
    verify.call([evidence] + private_file)
    rehearse.call("all", 0)
    puts "forget-images passed: offline and selector checks, rehearsal, approval scope, replay, same-ID avatar, all originals and retained history."
  end
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
