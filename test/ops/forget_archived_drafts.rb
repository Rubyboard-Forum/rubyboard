#!/usr/bin/env ruby
# Use a disposable socket-only native database and an unused table prefix.
# DISPOSABLE_TEST=yes PREFIX=forgetdraft<unused>_ ruby test/ops/forget_archived_drafts.rb smf20
require "open3"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

engine = ARGV.first
abort "Choose a supported disposable native private profile" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.one? && BoardMove::ENGINES.include?(engine)
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a fresh forgetdraft prefix on a local socket" unless /\Aforgetdraft[a-z0-9]{1,20}_\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?
cli = File.expand_path("../../bin/forum-move", __dir__)
created = []
begin
  # Ordinary native content may share the same IDs. The archived-draft
  # operation changes only the encrypted private history table.
  tables = if engine.start_with?("smf")
    { "members" => "id_member", "messages" => "id_msg", "personal_messages" => "id_pm", "attachments" => "id_attach" }
  elsif engine == "mybb18"
    { "users" => "uid", "posts" => "pid", "privatemessages" => "pmid", "attachments" => "aid" }
  else
    { "users" => "user_id", "posts" => "post_id", "privmsgs" => "msg_id", "attachments" => "attach_id" }
  end
  tables.each do |table, column|
    db.query("CREATE TABLE {prefix}#{table} (#{column} INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    created << table
    [42, 43].each { |id| db.insert(table, column => id, label: "Synthetic native #{table}") }
  end
  native = -> { tables.map { |table, column| db.query("SELECT * FROM {prefix}#{table} ORDER BY #{column}").rows } }
  untouched = native.call

  Dir.mktmpdir("forget-archived-drafts") do |dir|
    key, wrong = %w[history wrong].map { |file| File.join(File.realpath(dir), file) }
    [key, wrong].each { |file| BoardMove::HistoryCipher.generate(file) }
    origins = 5.times.map { SecureRandom.hex(16) }
    run = lambda do |verb, owner: nil, apply: nil, offline: "yes", history_key: key, reject: nil|
      env = { "OFFLINE_COPY" => offline, "DRAFT_OWNER" => owner, "APPLY" => apply,
        "MEDIA_ROOT" => nil, "HISTORY_KEY_FILE" => nil, "PRESERVE_DRAFTS" => nil }
      output, error, status = Open3.capture3(env, cli, verb, engine, history_key)
      secrets = ["Synthetic", key, wrong, *origins]
      raise "Sensitive details in CLI output" if secrets.any? { |s| (output + error).include?(s) }
      if reject
        raise "Expected a specific refusal for #{verb}: #{error}" unless !status.success? && output.empty? && error.match?(reject)
      else
        raise "Unexpected command failure for #{verb}: #{error}" unless status.success? && error.empty?
      end
      output
    end
    run.call("prepare-history")
    created << BoardMove::NativeHistoryStore::TABLE
    db = BoardTransfer::Database.new(connection, prefix)
    cipher = BoardMove::HistoryCipher.load!(key)
    build = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
    fingerprint = -> { db.query("SELECT seq,SHA2(entry,256),OCTET_LENGTH(entry) FROM {prefix}rubyboard_history ORDER BY seq").rows }
    now = Time.now.to_i
    codec = BoardMove::ProtectedDraft
    encode = lambda do |row, owner, origin, expiry = nil, bytes = nil|
      codec.each_record(engine: engine, origin: origin, row: row,
        signature: Digest::SHA256.hexdigest("Synthetic owner #{owner}"), bytes: bytes, member: owner, expires: expiry).to_a
    end
    draft = lambda do |owner, id, expiry|
      row = { "type" => "draft", "id" => id, "member" => owner, "forum" => 71, "topic" => 13,
        "time" => now - 60, "subject" => "Synthetic private forum draft", "body" => "Synthetic unposted text \x01" * 19_000,
        "markup" => "bbcode" }
      row["expires_at"] = expiry if expiry
      if engine != "smf20"
        row["native_draft_id"] = id + 100
        row["native_draft_digest"] = Digest::SHA256.hexdigest("Synthetic native draft #{owner} #{id}")
      end
      row
    end
    letter = lambda do |owner, id, expiry|
      { "type" => "mail_draft", "id" => id, "member" => owner, "time" => now - 80,
        "subject" => "Synthetic unsent mail", "body" => "Synthetic intended recipient information", "reply" => 42,
        "to" => [owner == 42 ? 43 : 42], "bcc" => [], "imported_until" => expiry }
    end
    upload = lambda do |id, bytes|
      { "type" => "draft_file", "id" => id, "draft" => 42, "time" => now - 50,
        "name" => "Synthetic private draft upload.txt", "released" => true, "file" => Digest::SHA256.hexdigest(bytes) }
    end
    first = encode.call(draft.call(42, 42, nil), 42, origins[0])
    first_mail = encode.call(letter.call(42, 42, now - 10), 42, origins[0], now - 10)
    file_bytes = Random.new(31).bytes(codec::PART_BYTES + 5)
    first_file = encode.call(upload.call(42, file_bytes), 42, origins[0], nil, file_bytes)
    another = encode.call(draft.call(42, 43, now + 86_400), 42, origins[1], now + 86_400)
    another_bytes = "Synthetic second file bytes\0\xff".b
    another_file = encode.call(upload.call(43, another_bytes).merge("draft" => 43), 42, origins[1], now + 86_400, another_bytes)
    other = encode.call(draft.call(43, 42, nil), 43, origins[2])
    other_mail = encode.call(letter.call(43, 42, now + 86_400), 43, origins[2], now + 86_400)
    other_bytes = "Synthetic other owner bytes\0\xff".b
    other_file = encode.call(upload.call(42, other_bytes), 43, origins[2], nil, other_bytes)
    evidence = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "report_evidences", "id" => 42,
      "member" => 42, "post" => 42, "time" => 2, "expires" => 3, "data" => { "note" => "Synthetic expired evidence" } },
      engine: "rubyboard", origin: origins[3])
    moderation = BoardMove::HistoryRecord.build({ "kind" => "moderation", "table" => "mod_log", "id" => 42,
      "member" => 42, "post" => 42, "time" => now - 1, "data" => { "reason" => "Synthetic ordinary history" } },
      engine: engine, origin: origins[3])
    private_file = BoardMove::ProtectedMailFile.each_record({ "id" => 42, "mail" => 42, "name" => "Synthetic sent attachment",
      "released" => false }, bytes: "Synthetic sent attachment bytes", binding: "{}", engine: engine, origin: origins[3],
      sender: 42, expires: now + 3600).to_a
    post_bytes = "Synthetic held post file".b
    post_file = BoardMove::ProtectedPostFile.each_record({ "type" => "attachment", "id" => 42, "post" => 42,
      "name" => "Synthetic held post file.txt", "released" => false, "file" => Digest::SHA256.hexdigest(post_bytes) },
      bytes: post_bytes, binding: "c" * 64, engine: engine, origin: origins[3], post: 42).to_a
    original = first + [evidence] + other + first_mail + private_file + another + [moderation] + other_mail +
      first_file + post_file + another_file + other_file
    selected = first + first_mail + first_file + another + another_file
    retained_other = other + other_mail + other_file

    append = lambda do |rows|
      db.snapshot(write: true, commit: true) do
        store = build.call.read(writing: true)
        rows.each { |row| store.append(row) }
        store.finish
      end
    end
    append.call(original)
    raise "Plaintext at rest" unless db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history WHERE INSTR(entry,'Synthetic')>0").rows == [[0]]

    verify = lambda do |expected|
      counts = expected.map { |row| BoardMove::HistoryRecord.expired?(row) ? "expired" : row.fetch("kind") }.tally
      raise "Incorrect CLI counts" unless JSON.parse(run.call("check-history")) == { "history" => counts }
      rows = []
      db.snapshot { build.call.read { |row| rows << row } }
      raise "Unexpected history content or order" unless rows == expected
      raise "Native tables changed" unless native.call == untouched
    end
    trial = lambda do |owner, count|
      before = fingerprint.call
      out = run.call("forget-drafts", owner: owner)
      raise "Trial changed sealed history" unless before == fingerprint.call
      raise "Trial touched native tables" unless native.call == untouched
      raise "Incorrect trial count" unless JSON.parse(out.lines.first) == { "draft_records" => count }
      out[/Rolled back\..*APPLY=([a-f0-9]{64})\s*\z/, 1] || raise("Missing erasure approval")
    end
    refuse = lambda do |owner, reason, **options|
      before = fingerprint.call
      run.call("forget-drafts", owner: owner, reject: reason, **options)
      raise "Refusal changed sealed history" unless fingerprint.call == before
      raise "Refusal touched native tables" unless native.call == untouched
    end
    commit = lambda do |owner, approval, count|
      out = run.call("forget-drafts", owner: owner, apply: approval)
      raise "Incorrect removal count" unless JSON.parse(out.lines.first) == { "draft_records" => count }
      confirmation = engine == "smf20" ? "Selected drafts removed." : "Selected protected draft records removed. Any native drafts remain."
      raise "Missing confirmation" unless out.include?(confirmation) && !out.include?("APPLY=")
    end

    verify.call(original)
    refuse.call("42", /OFFLINE_COPY=yes/, offline: nil)
    [nil, "", "0", "-1", "042", "42.0", "42:43", "42,43", " 42", "42 ", "all", "ALL", (2**63).to_s].each do |bad|
      refuse.call(bad, /DRAFT_OWNER/)
    end
    refuse.call("42", /History key|historical record/i, history_key: wrong)
    approval = trial.call("42", selected.length)
    other_approval = trial.call("43", retained_other.length)
    refuse.call("42", /OFFLINE_COPY=yes/, offline: nil, apply: approval)
    refuse.call("42", /Rehearse again/, apply: "0" * 64)
    refuse.call("43", /Rehearse again/, apply: approval)
    verify.call(original)

    appended = BoardMove::HistoryRecord.build({ "kind" => "warning", "table" => "warnings", "id" => 42,
      "member" => 42, "time" => now, "data" => { "reason" => "Synthetic unrelated later warning" } },
      engine: engine, origin: origins[4])
    append.call([appended])
    original << appended
    refuse.call("42", /Rehearse again/, apply: approval)
    refuse.call("43", /Rehearse again/, apply: other_approval)
    verify.call(original)
    other_approval = trial.call("43", retained_other.length)
    approval = trial.call("42", selected.length)
    commit.call("42", approval, selected.length)
    expected = original - selected
    verify.call(expected)
    refuse.call("43", /Rehearse again/, apply: other_approval)
    unavailable = /No matching|No .*draft|Draft.*unavailable|Archived.*unavailable/i
    refuse.call("42", /Rehearse again|#{unavailable.source}/i, apply: approval)
    refuse.call("42", unavailable)
    refuse.call("99", unavailable)
    commit.call("43", trial.call("43", retained_other.length), retained_other.length)
    expected -= retained_other
    verify.call(expected)
    raise "Independent records were lost" unless expected == [evidence, *private_file, moderation, *post_file, appended]
    puts "#{engine}: forget-drafts passed owner-only removal of forum drafts, unsent mail, uploads and all parts, expired records, stale approval, replay and privacy."
  end
ensure
  created.reverse_each { |name| db.query("DROP TABLE {prefix}#{name}") }
  connection.close
end
