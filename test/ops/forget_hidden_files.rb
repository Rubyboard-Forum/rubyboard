#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME and DB_USER for a socket-only disposable MariaDB.
# DISPOSABLE_TEST=yes PREFIX=forgethidden<unused>_ ruby test/ops/forget_hidden_files.rb smf21
require "open3"
require "tmpdir"
require "time"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

abort "Choose a disposable native profile" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ARGV.one? && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a fresh forgethidden prefix on a local socket" unless /\Aforgethidden[a-z0-9]{1,20}_\z/.match?(prefix) &&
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
  # Stand-ins for source tables. Even the native post and attachment whose
  # identifiers overlap the hidden file being forgotten must stay untouched.
  tables.each do |name, column|
    db.query("CREATE TABLE {prefix}#{name} (#{column} INT PRIMARY KEY, label VARCHAR(100)) ENGINE=InnoDB")
    created << name
    [42, 43].each { |id| db.insert(name, column => id, label: "Synthetic native #{name}") }
  end
  native = -> { tables.map { |name, column| db.query("SELECT * FROM {prefix}#{name} ORDER BY #{column}").rows } }
  untouched = native.call

  Dir.mktmpdir("forget-hidden-files") do |dir|
    key, wrong = %w[history wrong].map { |file| File.join(File.realpath(dir), file) }
    [key, wrong].each { |file| BoardMove::HistoryCipher.generate(file) }
    first_origin, second_origin = %w[a b].map { |prefix| prefix + SecureRandom.hex(16)[0, 31] }
    first_selector = "#{first_origin}:42"
    sibling_selector = "#{first_origin}:43"
    reused_selector = "#{second_origin}:42"
    run = lambda do |verb, selection: nil, apply: nil, offline: "yes", history_key: key, reject: nil|
      env = { "OFFLINE_COPY" => offline, "HIDDEN_FILE" => selection, "APPLY" => apply,
        "MEDIA_ROOT" => nil, "HISTORY_KEY_FILE" => nil, "PRESERVE_HIDDEN_FILES" => nil }
      output, error, status = Open3.capture3(env, cli, verb, engine, history_key)
      if (output + error).match?(/Synthetic|#{Regexp.escape(key)}|#{Regexp.escape(wrong)}|#{first_origin}|#{second_origin}/)
        raise "Sensitive details in CLI output"
      end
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
    parent = lambda do |profile, origin, kind, expiry|
      table, fields = case profile
      when "smf20", "smf21"
        ["messages", { "id_msg" => 42, "id_topic" => 71, "id_board" => 13, "id_member" => 42, "poster_time" => now - 60,
          "body" => "Synthetic removed post text" }]
      when "mybb18"
        ["posts", { "pid" => 42, "tid" => 71, "fid" => 13, "uid" => 42, "dateline" => now - 60,
          "message" => "Synthetic pending post text" }]
      else
        ["posts", { "post_id" => 42, "topic_id" => 71, "forum_id" => 13, "poster_id" => 42, "post_time" => now - 60,
          "post_text" => "Synthetic hidden post text" }]
      end
      BoardMove::HistoryRecord.build({ "kind" => kind, "table" => table, "id" => 42, "time" => now - 60,
        "expires" => expiry, "post" => 42, "member" => 42, "data" => fields }, engine: profile, origin: origin)
    end
    format = BoardMove::HiddenFile
    first_parent = parent.call(engine, first_origin, "removed", now - 1)
    # A protected history table may hold records from previous engines. Their
    # origin, not the current native database or attachment ID, identifies them.
    second_profile = engine == "phpbb33" ? "smf21" : "phpbb33"
    second_parent = parent.call(second_profile, second_origin, "pending", now + 86_400)
    first = format.each_record(parent: first_parent, id: 42, name: "Synthetic selected file Café.bin",
      bytes: Random.new(31).bytes(format::PART_BYTES + 5)).to_a
    sibling = format.each_record(parent: first_parent, id: 43, name: "Synthetic same-parent file.bin",
      bytes: "Synthetic sibling bytes\0\xff".b).to_a
    reused = format.each_record(parent: second_parent, id: 42, name: "Synthetic other origin.bin",
      bytes: Random.new(32).bytes(format::PART_BYTES + 7)).to_a
    kind = BoardMove::ProtectedPostFile
    binary = "Synthetic ordinary held post file".b
    ordinary_file = kind.each_record({ "type" => "attachment", "id" => 42, "post" => 42, "name" => "Synthetic held.bin",
      "released" => false, "file" => Digest::SHA256.hexdigest(binary) }, bytes: binary, binding: "b" * 64,
      engine: engine, origin: first_origin, post: 42).to_a
    evidence = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "report_evidences", "id" => 42,
      "post" => 42, "time" => 2, "expires" => 3, "data" => { "note" => "Synthetic expired evidence" } },
      engine: "rubyboard", origin: first_origin)
    moderation = BoardMove::HistoryRecord.build({ "kind" => "moderation", "table" => "mod_log", "id" => 42,
      "post" => 42, "time" => now - 1, "data" => { "reason" => "Synthetic ordinary history" } },
      engine: engine, origin: second_origin)
    local = BoardMove::HistoryRecord.build({ "kind" => "removed", "table" => "posts", "id" => 42, "time" => now,
      "member" => 42, "data" => { "removed_at" => Time.at(now).utc.iso8601, "body" => "Synthetic removed reply" } },
      engine: "rubyboard", origin: SecureRandom.hex(16))
    photo = format.each_record(parent: local, id: 42, name: "Synthetic deleted photo.jpg", bytes: "Synthetic JPEG",
      local: { "source_table" => "post_images", "source_id" => 42, "alt" => "Synthetic alternate text" }).to_a
    original = [first_parent] + first + [evidence, second_parent] + reused + [moderation] + sibling + ordinary_file + [local] + photo

    db.snapshot(write: true, commit: true) do
      store = build.call.read(writing: true)
      original.each { |row| store.append(row) }
      store.finish
    end
    raise "Plaintext at rest" unless db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history WHERE INSTR(entry,'Synthetic')>0").rows == [[0]]

    verify = lambda do |expected|
      counts = expected.map { |row| BoardMove::HistoryRecord.expired?(row) ? "expired" : row.fetch("kind") }.tally
      raise "Incorrect CLI counts" unless JSON.parse(run.call("check-history")) == { "history" => counts }
      rows = []
      db.snapshot { build.call.read { |row| rows << row } }
      raise "Unexpected history content or order" unless rows == expected
      raise "Native tables changed" unless native.call == untouched
    end
    trial = lambda do |selection, count|
      before = fingerprint.call
      out = run.call("forget-hidden-file", selection: selection)
      raise "Trial changed sealed history" unless before == fingerprint.call
      raise "Trial touched native tables" unless native.call == untouched
      raise "Incorrect trial count" unless JSON.parse(out.lines.first) == { "historical_file_records" => count }
      out[/Rolled back\..*APPLY=([a-f0-9]{64})\s*\z/, 1] || raise("Missing erasure approval")
    end
    refuse = lambda do |selection, reason, **options|
      before = fingerprint.call
      run.call("forget-hidden-file", selection: selection, reject: reason, **options)
      raise "Refusal changed sealed history" unless fingerprint.call == before
      raise "Refusal touched native tables" unless native.call == untouched
    end
    commit = lambda do |selection, approval, count|
      out = run.call("forget-hidden-file", selection: selection, apply: approval)
      raise "Incorrect removal count" unless JSON.parse(out.lines.first) == { "historical_file_records" => count }
      raise "Missing confirmation" unless out.include?("Removal applied.") && !out.include?("APPLY=")
    end

    verify.call(original)
    refuse.call(first_selector, /OFFLINE_COPY=yes/, offline: nil)
    [nil, "", "42", "all", first_origin, "#{first_origin}:042", "#{first_origin}:0", "#{first_origin}:-1",
      "#{first_origin.upcase}:42", "#{first_origin}:42:43", "#{first_origin}:#{2**63}"].each do |bad|
      refuse.call(bad, /HIDDEN_FILE/)
    end
    unavailable = /Historical file unavailable|No matching|No .*hidden file/i
    refuse.call("#{first_origin}:99", unavailable)
    refuse.call("#{'f' * 32}:42", unavailable)
    refuse.call(first_selector, /History key|historical record/i, history_key: wrong)

    approval = trial.call(first_selector, first.length)
    stale_reused = trial.call(reused_selector, reused.length)
    refuse.call(first_selector, /OFFLINE_COPY=yes/, offline: nil, apply: approval)
    refuse.call(first_selector, /Rehearse again/, apply: "0" * 64)
    refuse.call(sibling_selector, /Rehearse again/, apply: approval)
    refuse.call(reused_selector, /Rehearse again/, apply: approval)
    verify.call(original)

    # Even an unrelated appended history row changes the reviewed archive.
    appended = BoardMove::HistoryRecord.build({ "kind" => "warning", "table" => "warnings", "id" => 42,
      "member" => 42, "time" => now, "data" => { "reason" => "Synthetic new unrelated row" } },
      engine: engine, origin: SecureRandom.hex(16))
    db.snapshot(write: true, commit: true) do
      store = build.call.read(writing: true)
      store.append(appended)
      store.finish
    end
    original << appended
    refuse.call(first_selector, /Rehearse again/, apply: approval)
    verify.call(original)
    approval = trial.call(first_selector, first.length)
    commit.call(first_selector, approval, first.length)
    expected = original - first
    verify.call(expected)
    refuse.call(first_selector, /Rehearse again|#{unavailable.source}/i, apply: approval)
    refuse.call(first_selector, unavailable)
    refuse.call(reused_selector, /Rehearse again/, apply: stale_reused)
    sibling_trial = trial.call(sibling_selector, sibling.length)
    reuse_trial = trial.call(reused_selector, reused.length)
    commit.call(reused_selector, reuse_trial, reused.length)
    expected -= reused
    verify.call(expected)
    refuse.call(sibling_selector, /Rehearse again/, apply: sibling_trial)
    commit.call(sibling_selector, trial.call(sibling_selector, sibling.length), sibling.length)
    expected -= sibling
    verify.call(expected)
    raise "Parent or independent history lost" unless expected == [first_parent, evidence, second_parent, moderation, *ordinary_file, local, *photo, appended]
    refuse.call(reused_selector, unavailable)
    puts "#{engine}: forget-hidden-file passed offline, exact origin and ID selection, expired file removal, stale approval, replay, and unrelated history/privacy checks."
  end
ensure
  created.reverse_each { |name| db.query("DROP TABLE {prefix}#{name}") }
  connection.close
end
