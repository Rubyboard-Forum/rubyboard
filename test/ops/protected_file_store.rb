#!/usr/bin/env ruby
# Real encrypted attachment records on a new prefix of a socket-only
# disposable MariaDB lab. The script removes only its own synthetic tables.
require "trilogy"
require "tmpdir"
require "open3"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

abort "Use a disposable database" unless ENV["DISPOSABLE_TEST"] == "yes"
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Choose an unused test prefix beginning with filetest on a local socket" unless
  /\Afiletest[a-z0-9]+_\z/.match?(prefix) && socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

def rejected
  yield
  raise "Expected rejected protected attachment stream"
rescue BoardTransfer::Invalid
end

engine = "mybb18"
format = BoardMove::ProtectedMailFile
created = []
begin
  db.query("CREATE TABLE {prefix}users (id INT PRIMARY KEY, label VARCHAR(50)) ENGINE=InnoDB")
  created << "users"
  db.insert("users", id: 1, label: "unrelated native account")
  Dir.mktmpdir("protected-file-store") do |dir|
    path = File.realpath(dir)
    key, wrong = %w[key wrong].map { |name| File.join(path, name) }
    [key, wrong].each { |file| BoardMove::HistoryCipher.generate(file) }
    cli = lambda do |verb, file = key, apply: nil, reject: false|
      env = { "OFFLINE_COPY" => "yes", "APPLY" => apply, "MEDIA_ROOT" => nil }
      output, error, status = Open3.capture3(env, File.expand_path("../../bin/forum-move", __dir__), verb, engine, file)
      raise "Unexpected command result #{verb}: #{error}" unless status.success? != reject
      raise "Plaintext in diagnostics" if (output + error).match?(/Synthetic private filename|Synthetic private comment|Historical witness/)
      output
    end
    cli.call("prepare-history")
    created << "rubyboard_history"
    cli.call("prepare-history", reject: true)
    db = BoardTransfer::Database.new(connection, prefix)
    cipher = BoardMove::HistoryCipher.load!(key)
    build = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
    fingerprint = lambda do
      db.query("SELECT seq,SHA2(entry,256),OCTET_LENGTH(entry) FROM {prefix}rubyboard_history ORDER BY seq").rows
    end
    native_account = -> { db.query("SELECT id,label FROM {prefix}users ORDER BY id").rows }
    original_account = native_account.call
    now = Time.now.to_i
    origin = SecureRandom.hex(16)
    ordinary = (1..10).map do |id|
      row = { "kind" => "moderation", "id" => id, "table" => "moderation_log", "time" => now - 60,
        "data" => { "body" => "Historical witness #{id} <tag>" } }
      if id == 1
        row.merge!("kind" => "evidence", "table" => "report_evidences", "expires" => now - 1)
      end
      BoardMove::HistoryRecord.build(row, engine: "rubyboard", origin: origin)
    end

    bytes = Random.new(20261221).bytes(format::MAX_BYTES)
    small = Random.new(17).bytes(format::PART_BYTES + 137)
    # More than 50 records, with a large file straddling store read batches.
    # Its digest is computed from all 16 MiB, including arbitrary binary data.
    fixture = lambda do |id, data, expiry, binding:, record_origin: origin|
      file = { "type" => "mail_file", "id" => id, "mail" => 820 + id, "name" => "Synthetic private filename #{id} — ñ.txt",
        "comment" => "Synthetic private comment #{id}", "time" => now - 60, "released" => true,
        "file" => Digest::SHA256.hexdigest(data) }
      format.each_record(file, bytes: data, binding: binding, engine: engine, origin: record_origin, sender: 1, expires: expiry)
    end
    large_binding = "x" * format::MAX_BINDING
    small_binding = "Synthetic binding"
    rejected { fixture.call(1, bytes + "\0", now - 1, binding: small_binding).first }
    full_parts = bytes.bytesize.ceildiv(format::PART_BYTES)
    small_parts = small.bytesize.ceildiv(format::PART_BYTES)
    db.snapshot(write: true, commit: true) do
      store = build.call.read(writing: true)
      ordinary.first(8).each { |row| store.append(row) }
      fixture.call(1, bytes, now - 1, binding: large_binding).each { |row| store.append(row) }
      fixture.call(2, small, now + 86_400, binding: small_binding).each { |row| store.append(row) }
      ordinary.last(2).each { |row| store.append(row) }
      store.finish
    end

    assert_files = lambda do |expected, expected_ordinary|
      seen, unrelated = [], []
      db.snapshot do
        protected_rows = Enumerator.new do |out|
          build.call.read do |row|
            if [format::HEAD, format::PART].include?(row["kind"])
              out << row
            else
              unrelated << row
            end
          end
        end
        format.each_file(protected_rows) do |header, data|
          id = header.fetch("id")
          original_bytes, binding, expiry = expected.fetch(id)
          meta = header.fetch("data")
          unless data == original_bytes && meta.values_at("sha256", "size", "binding", "parts", "released", "mail", "time") ==
              [Digest::SHA256.hexdigest(original_bytes), original_bytes.bytesize, binding, original_bytes.bytesize.ceildiv(format::PART_BYTES), false, 820 + id, now - 60] &&
              header.values_at("engine", "origin", "member", "expires") == [engine, origin, 1, expiry] &&
              meta.values_at("name", "comment") == ["Synthetic private filename #{id} — ñ.txt", "Synthetic private comment #{id}"]
            raise "Incorrect protected attachment payload or metadata"
          end
          seen << id
        end
      end
      raise "Missing or repeated attachment" unless seen == expected.keys
      raise "Ordinary history changed" unless unrelated == expected_ordinary
    end
    all_files = { 1 => [bytes, large_binding, now - 1], 2 => [small, small_binding, now + 86_400] }
    assert_files.call(all_files, ordinary)
    raise "Plaintext at rest" unless db.query(<<~SQL).rows == [[0]]
      SELECT COUNT(*) FROM {prefix}rubyboard_history
      WHERE INSTR(entry,'Synthetic private filename')>0 OR INSTR(entry,'Synthetic private comment')>0
        OR INSTR(entry,'Historical witness')>0
    SQL
    original = fingerprint.call
    raise "Unexpected history row count" unless original.size == 1 + ordinary.size + full_parts + small_parts + 2
    cli.call("check-history", wrong, reject: true)
    raise "Incorrect private history counts" unless JSON.parse(cli.call("check-history"))["history"] == {
      "expired" => full_parts + 2, format::HEAD => 1, format::PART => small_parts, "moderation" => 9
    }
    rehearse = lambda do |count|
      output = cli.call("prune-history")
      raise "Incorrect prune count" unless JSON.parse(output.lines.first) == { "expired" => count }
      output[/APPLY=([0-9a-f]{64})/, 1] || raise("Missing trial digest")
    end

    approval = rehearse.call(full_parts + 2)
    raise "Dry run changed history" unless fingerprint.call == original
    cli.call("prune-history", apply: "0" * 64, reject: true)
    raise "Rejected approval changed history" unless fingerprint.call == original
    cli.call("prune-history", apply: approval)
    assert_files.call(all_files.slice(2), ordinary.drop(1))
    kept = fingerprint.call
    raise "Unexpected retained record count" unless kept.size == ordinary.size + small_parts + 1
    cli.call("prune-history", apply: approval, reject: true)
    raise "Replayed approval changed history" unless fingerprint.call == kept

    # A second rehearsal made before the cutoff is no longer valid once
    # the attachment expires, even with no change to the sealed rows.
    expiry = Time.now.to_i + 8
    db.snapshot(write: true, commit: true) do
      store = build.call.read(writing: true)
      fixture.call(3, "short".b, expiry, binding: small_binding, record_origin: SecureRandom.hex(16)).each { |row| store.append(row) }
      store.finish
    end
    cooling = fingerprint.call
    stale = rehearse.call(0)
    sleep([expiry - Time.now.to_f + 0.1, 0].max)
    cli.call("prune-history", apply: stale, reject: true)
    raise "Expired approval changed history" unless fingerprint.call == cooling
    cli.call("prune-history", apply: rehearse.call(2))
    assert_files.call(all_files.slice(2), ordinary.drop(1))

    # Construct authentic but malformed streams using the fixture key.
    # A read must reject the transaction rather than allow an earlier
    # ordinary read or a partial attachment to become durable.
    bad = fixture.call(4, small, now + 86_400, binding: small_binding, record_origin: SecureRandom.hex(16)).to_a
    changed_expiry = Marshal.load(Marshal.dump(bad.last))
    changed_expiry["expires"] += 1
    changed_payload = Marshal.load(Marshal.dump(bad.last))
    payload = Base64.strict_decode64(changed_payload.fetch("data").fetch("payload"))
    payload.setbyte(0, payload.getbyte(0) ^ 1)
    changed_payload["data"]["payload"] = Base64.strict_encode64(payload)
    variants = [[bad[1]], bad.first(2), [bad[0], bad[1], changed_expiry],
      [bad[0], bad[1], changed_payload], bad + bad]
    baseline = fingerprint.call
    variants.each do |records|
      rejected do
        db.snapshot(write: true, commit: true) do
          store = build.call.read(writing: true)
          db.update("users", "id", 1, label: "must roll back")
          records.each { |row| store.append(row) }
          store.finish
        end
      end
      raise "Invalid record transaction committed" unless fingerprint.call == baseline && native_account.call == original_account
    end

    # Prune mutates earlier rows as it reads them. Verify that a corrupt
    # suffix also rolls back those preceding updates in the CLI paths. Seal
    # an already malformed lab archive directly, bypassing normal append.
    healthy = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
    manifest = cipher.open(healthy.first.last, ["manifest", engine])
    variants.each do |records|
      db.snapshot(write: true, commit: true) do
        count = manifest.fetch("count")
        archive = manifest.fetch("archive")
        digest = Digest::SHA256.new
        healthy.drop(1).each { |_, token| digest.update(token + "\n") }
        records.each do |row|
          count += 1
          token = cipher.seal(row, ["native", engine, archive, count])
          db.insert("rubyboard_history", seq: count, entry: token)
          digest.update(token + "\n")
        end
        db.update("rubyboard_history", "seq", 0, entry: cipher.seal(
          { archive: archive, count: count, digest: digest.hexdigest }, ["manifest", engine]))
      end
      malformed = fingerprint.call
      cli.call("check-history", reject: true)
      cli.call("prune-history", reject: true)
      cli.call("prune-history", apply: "0" * 64, reject: true)
      raise "Invalid prune changed history" unless fingerprint.call == malformed
      db.snapshot(write: true, commit: true) do
        db.query("DELETE FROM {prefix}rubyboard_history")
        healthy.each { |seq, entry| db.insert("rubyboard_history", seq: seq, entry: entry) }
      end
      raise "Failed to restore synthetic history fixture" unless fingerprint.call == baseline
    end
    assert_files.call(all_files.slice(2), ordinary.drop(1))
    raise "Native account changed" unless native_account.call == original_account
    puts "Protected mail files passed: #{bytes.bytesize} bytes, #{full_parts} parts across batches, encryption, key checks, exact reassembly, expiry, stale approvals and invalid stream rollback."
  end
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
