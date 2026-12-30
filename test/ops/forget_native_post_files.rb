#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME and DB_USER for a socket-only disposable MariaDB.
# DISPOSABLE_TEST=yes PREFIX=forgetpost<unused>_ ruby test/ops/forget_native_post_files.rb smf21
require "open3"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

abort "Choose a disposable native profile" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ARGV.one? && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a fresh forgetpost prefix on a local socket" unless /\Aforgetpost[a-z0-9]{1,20}_\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

tables = case engine
when "mybb18" then { "users" => "uid", "posts" => "pid", "attachments" => "aid" }
when "smf20", "smf21" then { "members" => "id_member", "messages" => "id_msg", "attachments" => "id_attach" }
else { "users" => "user_id", "posts" => "post_id", "attachments" => "attach_id" }
end
cli = File.expand_path("../../bin/forum-move", __dir__)
created = []
begin
  # Stand-ins for the native tables. The command must touch only its
  # encrypted archive, even for an attachment with the selected post ID.
  tables.each do |name, key|
    db.query("CREATE TABLE {prefix}#{name} (#{key} INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    created << name
    [41, 42].each { |id| db.insert(name, key => id, label: "Synthetic #{name} #{id}") }
  end
  native = -> { tables.map { |name, key| db.query("SELECT * FROM {prefix}#{name} ORDER BY #{key}").rows } }
  untouched = native.call

  Dir.mktmpdir("forget-native-post-files") do |dir|
    key = File.join(File.realpath(dir), "history")
    BoardMove::HistoryCipher.generate(key)
    run = lambda do |verb, post: nil, apply: nil, offline: "yes", reject: nil|
      env = { "OFFLINE_COPY" => offline, "HELD_POST" => post, "DETAILS_POST" => post, "APPLY" => apply,
        "PRESERVE_POST_FILES" => nil, "MEDIA_ROOT" => nil, "HISTORY_KEY_FILE" => nil }
      out, err, status = Open3.capture3(env, cli, verb, engine, key)
      raise "Sensitive details in CLI output" if (out + err).match?(/Synthetic|#{Regexp.escape(key)}/)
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
    origin = SecureRandom.hex(16)
    format = BoardMove::ProtectedPostFile
    held = lambda do |post, id, bytes|
      row = { "type" => "attachment", "id" => id, "post" => post + 100, "name" => "Synthetic café #{id}.bin",
        "released" => false, "file" => Digest::SHA256.hexdigest(bytes) }
      format.each_record(row, bytes: bytes, post: post, engine: engine, origin: origin,
        binding: Digest::SHA256.hexdigest("post #{post}")).to_a
    end
    # Native post IDs deliberately collide with file IDs on other posts.
    first = held.call(41, 42, Random.new(31).bytes(format::PART_BYTES + 5))
    second = held.call(41, 43, "Synthetic second held file\0\xff".b)
    other = held.call(42, 41, Random.new(32).bytes(format::PART_BYTES + 7))
    evidence = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "reports", "id" => 41,
      "post" => 41, "time" => 2, "expires" => 3, "data" => { "note" => "Synthetic expired evidence" } },
      engine: "rubyboard", origin: SecureRandom.hex(16))
    image = BoardMove::ProtectedImage.each_record(kind: "image", id: 41, owner: 41, engine: engine,
      origin: SecureRandom.hex(16), rendered: "b" * 64, binding: "c" * 64, bytes: "Synthetic photo").to_a
    mail = { "id" => 41, "mail" => 41, "name" => "Synthetic correspondence", "released" => false }
    private_file = BoardMove::ProtectedMailFile.each_record(mail, bytes: "Synthetic private bytes",
      sender: 41, binding: "{}", engine: engine, origin: SecureRandom.hex(16), expires: Time.now.to_i + 3600).to_a
    details = [41, 42].map do |post|
      data = { "media" => "attachment", "binding" => "9" * 64, "rendered" => "a" * 64,
        "details" => JSON.generate("filename" => "Synthetic private file #{post}") }
      BoardMove::HistoryRecord.build({ "kind" => "post_file_details", "table" => "attachments", "id" => post + 100,
        "post" => post, "time" => 0, "data" => data }, engine: engine, origin: SecureRandom.hex(16))
    end
    original = [evidence] + first + image + second + private_file + other + details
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
      raise "Native tables changed" unless native.call == untouched
    end
    trial = lambda do |post, count|
      before = fingerprint.call
      out = run.call("forget-post-files", post: post)
      raise "Trial changed sealed history" unless before == fingerprint.call
      raise "Incorrect trial count" unless JSON.parse(out.lines.first) == { "held_file_records" => count }
      out[/Rolled back\..*APPLY=([a-f0-9]{64})\s*\z/, 1] || raise("Missing erasure approval")
    end
    refuse = lambda do |post, reason, **options|
      before = fingerprint.call
      run.call("forget-post-files", post: post, reject: reason, **options)
      raise "Refusal changed sealed history" unless fingerprint.call == before
    end
    commit = lambda do |post, approval, count|
      out = run.call("forget-post-files", post: post, apply: approval)
      raise "Incorrect removal count" unless JSON.parse(out.lines.first) == { "held_file_records" => count }
      raise "Missing confirmation" unless out.include?("Selected held files removed.") && !out.include?("APPLY=")
    end

    verify.call(original)
    refuse.call("all", /OFFLINE_COPY=yes/, offline: nil)
    [nil, "", "0", "041", "-1", "post:41", "all ", (2**63).to_s].each do |bad|
      refuse.call(bad, /HELD_POST|native post ID/)
    end
    selected_count = first.length + second.length
    approval = trial.call("41", selected_count)
    stale = trial.call("42", other.length)
    trial.call("141", 0)
    refuse.call("41", /OFFLINE_COPY=yes/, offline: nil, apply: approval)
    refuse.call("41", /Rehearse again/, apply: "0" * 64)
    refuse.call("42", /Rehearse again/, apply: approval)
    refuse.call("all", /Rehearse again/, apply: approval)
    verify.call(original)
    commit.call("41", approval, selected_count)
    retained = [evidence] + image + private_file
    verify.call(retained + other + details)
    refuse.call("41", /Rehearse again/, apply: approval)
    refuse.call("42", /Rehearse again/, apply: stale)
    # These selectors now cover identical rows. Approval must still bind
    # to the operator's precise choice.
    single = trial.call("42", other.length)
    all = trial.call("all", other.length)
    refuse.call("all", /Rehearse again/, apply: single)
    commit.call("all", all, other.length)
    verify.call(retained + details)
    trial.call("all", 0)

    run.call("forget-file-details", post: "0", reject: /DETAILS_POST/)
    run.call("forget-file-details", post: "43", reject: /No protected/)
    ["41", "all"].each_with_index do |selected, index|
      before = fingerprint.call
      out = run.call("forget-file-details", post: selected)
      proof = out[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing file detail removal approval")
      raise "Unexpected count" unless JSON.parse(out.lines.first) == { "file_details" => 1 }
      other_selector = index.zero? ? "all" : "42"
      run.call("forget-file-details", post: other_selector, apply: proof, reject: /Rehearse again/)
      raise "File details trial changed history" unless before == fingerprint.call
      run.call("forget-file-details", post: selected, apply: proof)
      verify.call(retained + details.drop(index + 1))
      run.call("forget-file-details", post: selected, apply: proof, reject: /Rehearse again/)
    end
    puts "#{engine}: forget-file-details passed scoped deletion, replay refusal and isolation of originals, native uploads and unrelated history."
    puts "#{engine}: forget-post-files passed offline, selection, rehearsal, replay, scoped and complete removal, retained records."
  end
ensure
  created.reverse_each { |name| db.query("DROP TABLE {prefix}#{name}") }
  connection.close
end
