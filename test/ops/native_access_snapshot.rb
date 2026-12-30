#!/usr/bin/env ruby
# Direct native history integration. Every write is confined to a fresh
# synthetic socket-only schema, with no writes to the template.
require "base64"
require "digest"
require "securerandom"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/access_snapshot"
require_relative "../../lib/board_move/native_history"

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
abort "Unknown profile selection" unless (ARGV - profiles.keys).empty?
originals = profiles.keys.rotate(1)
origins = profiles.keys.zip(originals).to_h
profiles = profiles.slice(*ARGV) if ARGV.any?
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose existing synthetic schemas and private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
ENV["PRESERVE_ACCESS"] = "yes"
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Private socket-only laboratory required" unless connection.query("SELECT @@skip_networking").rows == [[1]]

def check(value, error)
  raise error unless value
end

def rejects
  yield
  raise "Expected protected access snapshot rejection"
rescue BoardMove::Invalid
  true
end

def native_access_tables(engine)
  return %w[users groups user_group acl_groups acl_users banlist] if engine.start_with?("phpbb")
  return %w[members membergroups permissions board_permissions ban_groups ban_items] if engine.start_with?("smf")
  %w[users usergroups forumpermissions banned]
end

def synthetic_access(engine)
  now = Time.now.to_i
  phpbb = engine.start_with?("phpbb")
  smf = engine.start_with?("smf")
  group, membership, acl, ban = if phpbb
    %w[groups user_group acl_groups banlist]
  elsif smf
    %w[membergroups members board_permissions ban_groups]
  else
    %w[usergroups users forumpermissions banned]
  end
  group_id = phpbb ? "group_id" : smf ? "id_group" : "gid"
  member_id = phpbb ? "user_id" : smf ? "id_member" : "uid"
  label = smf || phpbb ? "group_name" : "title"
  group_row = { "type" => "access_group", "table" => group, "id" => 12, "name" => "Synthetic access sentinel café",
    "data" => { group_id => 12, label => "Synthetic access sentinel café" } }
  active = { "type" => "access_member", "table" => membership, "member" => 101, "group" => 12,
    "active" => true, "data" => { member_id => 101, group_id => 12 } }
  active["data"].merge!("user_pending" => 0, "group_leader" => 1) if phpbb
  inactive = Marshal.load(Marshal.dump(active))
  inactive["active"] = false
  if phpbb
    inactive["data"].merge!("user_pending" => 1, "group_leader" => 0)
  elsif smf
    inactive["data"]["id_post_group"] = 12
  else
    inactive["data"]["additionalgroups"] = "12"
  end
  expired = { "type" => "access_ban", "table" => ban, "member" => 101, "starts" => now - 900,
    "ends" => now - 60, "active" => false, "data" => { member_id => 101, "reason" => "Synthetic expired sanction" } }
  retained = { "type" => "access_ban", "table" => ban, "member" => 102, "starts" => now - 100,
    "ends" => 0, "active" => true, "data" => { member_id => 102, "reason" => "Synthetic active sanction" } }
  # Keep enough realistic rules to require several authenticated chunks.
  rules = (1..7000).map do |i|
    allowed = i.odd? ? 0 : 1
    attributes = if phpbb
      { "group_id" => 12, "forum_id" => i, "auth_option_id" => 27, "auth_setting" => allowed.zero? ? -1 : 1 }
    elsif smf
      { "id_group" => 12, "id_profile" => i, "permission" => "post_reply_any", "add_deny" => allowed }
    else
      { "fid" => i, "gid" => 12, "canview" => allowed, "canviewthreads" => allowed, "canpostthreads" => 0 }
    end
    { "type" => "access_rule", "table" => acl, "forum" => i, "group" => 12, "member" => 0, "data" => attributes }
  end
  rows = [group_row, active, inactive, active, expired, retained, *rules]
  rows.each { |row| BoardMove::AccessRecord.validate!(row) }
  rows
end

def read_snapshot(db, engine, cipher)
  history = []
  decoded = []
  verifier = BoardMove::AccessSnapshot::Verifier.new do |chunk, row|
    check(chunk.fetch("kind") == "access_snapshot", "Invalid verifier chunk")
    decoded << row
  end
  db.snapshot do
    BoardMove::NativeHistoryStore.new(db, engine, cipher).read do |row|
      history << row
      verifier.accept(row)
    end
    verifier.finish!
  end
  [history, decoded]
end

def raw_history(db)
  db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
end

def native_state(db, tables)
  tables.to_h do |table|
    rows = db.query("SELECT * FROM {prefix}#{table}").rows
    [table, Digest::SHA256.hexdigest(Marshal.dump(rows))]
  end
end

package_class = Struct.new(:engine, :approval, :history_key, keyword_init: true)
schema = "rb_access_snapshot53_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  Dir.mktmpdir("native-access-key") do |dir|
    path = File.realpath(dir)
    key, wrong = %w[key wrong].map { |file| File.join(path, file) }
    [key, wrong].each { |file| BoardMove::HistoryCipher.generate(file) }
    cipher, wrong_cipher = [key, wrong].map { |file| BoardMove::HistoryCipher.load!(file) }
    profiles.each do |engine, suffix|
      origin = origins.fetch(engine)
      rows = synthetic_access(origin)
      package = package_class.new(engine: origin, approval: Digest::SHA256.hexdigest(JSON.generate(rows)), history_key: cipher)
      prefix = "snapshot_#{suffix}_"
      db = BoardTransfer::Database.new(connection, prefix)
      # qa484 is intentionally a reduced synthetic schema. Clone every
      # relevant table it actually supplies, including accounts and groups.
      available = connection.query("SELECT table_name FROM information_schema.tables WHERE table_schema='#{template}'").rows.flatten
      tables = native_access_tables(engine).select { |table| available.include?("#{base}#{suffix}_#{table}") }
      check(tables.first(2) == native_access_tables(engine).first(2), "Fixture lacks native account/group tables")
      tables.each do |table|
        source = "#{base}#{suffix}_#{table}"
        db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{source}")
        db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
        db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{source}")
      end
      before_native = native_state(db, tables)

      # Explicitly prepared protected history is required.
      rejects { BoardMove::NativeHistory.new(db, engine, package).save_access_snapshot(rows) }
      BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
      db = BoardTransfer::Database.new(connection, prefix)

      # Simulate adjacent ordinary records retained by an earlier move.
      now = Time.now.to_i
      expired = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "report_evidences",
        "id" => 1, "time" => now - 90, "expires" => now - 1, "data" => { "body" => "Synthetic expired evidence" } },
        engine: "rubyboard", origin: SecureRandom.hex(16))
      kept = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "report_evidences",
        "id" => 2, "time" => now - 90, "expires" => now + 86_400, "data" => { "body" => "Synthetic retained evidence" } },
        engine: "rubyboard", origin: SecureRandom.hex(16))
      db.snapshot(write: true, commit: true) do
        store = BoardMove::NativeHistoryStore.new(db, engine, cipher).read(writing: true)
        [expired, kept].each { |row| store.append(row) }
        store.finish
      end
      before = raw_history(db)

      # NativeHistory owns the store and must leave the entire manifest and
      # every access table unchanged when the surrounding trial rolls back.
      db.snapshot(write: true, commit: false) do
        history = BoardMove::NativeHistory.new(db, engine, package)
        history.prepare
        history.save_access_snapshot(rows)
        history.finish
        check(raw_history(db).size > before.size + 1, "Snapshot not split into multiple chunks")
      end
      check(raw_history(db) == before && native_state(db, tables) == before_native, "Trial changed native access or history")

      db.snapshot(write: true, commit: true) do
        history = BoardMove::NativeHistory.new(db, engine, package)
        history.prepare
        history.save_access_snapshot(rows)
        history.finish
      end
      committed = raw_history(db)
      check(committed.none? { |_, token| token.include?("Synthetic access sentinel") ||
        token.include?("Synthetic expired sanction") || token.include?("post_reply_any") }, "Access data stored as plaintext")
      history, decoded = read_snapshot(db, engine, cipher)
      chunks = history.select { |row| row["kind"] == "access_snapshot" }
      check(chunks.size > 1, "Expected multi-chunk access snapshot")
      check(chunks.map { |r| r["id"] } == (1..chunks.size).to_a, "Unexpected access snapshot chunk numbering")
      check(chunks.all? { |r| r["data"].values_at("approval", "count", "parts") == [package.approval, rows.size, chunks.size] },
        "Chunk metadata did not bind the source package and complete access row count")
      check(chunks.all? { |r| r["table"] == "access_snapshot" && r["engine"] == origin &&
        r["original"] == {} && r.slice(*BoardMove::HistoryRecord::LINKS).empty? }, "Snapshot introduced native links")
      check(history.reject { |row| row["kind"] == "access_snapshot" } == [expired, kept], "Unrelated history changed")
      check(decoded == rows, "Access rows, original identities, order, duplicates or raw flags changed")
      check(decoded[1] == decoded[3] && decoded[2]["active"] == false && decoded[4]["active"] == false &&
        decoded[5]["active"] == true, "Membership or sanction state changed")
      check(native_state(db, tables) == before_native, "Protected evidence changed active native access")

      rejects { read_snapshot(db, engine, wrong_cipher) }
      db.snapshot(write: true, commit: false) do
        db.query("DELETE FROM {prefix}rubyboard_history WHERE seq=#{committed.last.first}")
        rejects { BoardMove::NativeHistoryStore.new(db, engine, cipher).read }
      end
      db.snapshot(write: true, commit: false) do
        first, second = committed.last(2)
        db.update("rubyboard_history", "seq", second.first, entry: first.last)
        rejects { BoardMove::NativeHistoryStore.new(db, engine, cipher).read }
      end
      check(raw_history(db) == committed, "Wrong key or damaged snapshot test changed history")

      # Prune ordinary expired history, resequencing the authenticated
      # access chunks without modifying any original access record.
      removed, approval = BoardMove::NativeHistoryStore.new(db, engine, cipher).prune
      check(removed == 1 && raw_history(db) == committed, "Prune trial changed retained access snapshot")
      rejects { BoardMove::NativeHistoryStore.new(db, engine, cipher).prune(apply: "0" * 64) }
      check(raw_history(db) == committed, "Wrong prune approval changed history")
      applied, = BoardMove::NativeHistoryStore.new(db, engine, cipher).prune(apply: approval)
      check(applied == 1, "Prune did not remove exactly the expired ordinary record")
      after, recovered = read_snapshot(db, engine, cipher)
      check(after == [kept, *chunks] && recovered == rows, "Prune changed protected access snapshot")
      check(native_state(db, tables) == before_native, "Prune changed active native access")

      selected = chunks.first.fetch("origin")
      _, stale_remove_approval = BoardMove::NativeHistoryStore.new(db, engine, cipher).remove_access_snapshot(origin: selected)

      # Leave a second independently authenticated source snapshot next to
      # the one the operator selects, as well as ordinary retained evidence.
      second_rows = [
        { "type" => "access_group", "table" => "groups", "id" => 5, "name" => "Synthetic RubyBoard group", "data" => { "id" => 5 } },
        { "type" => "access_member", "table" => "memberships", "member" => 7, "group" => 5, "active" => false,
          "data" => { "member_id" => 7, "group_id" => 5 } }
      ]
      second_package = package_class.new(engine: "rubyboard", approval: Digest::SHA256.hexdigest(JSON.generate(second_rows)), history_key: cipher)
      db.snapshot(write: true, commit: true) do
        writer = BoardMove::NativeHistory.new(db, engine, second_package)
        writer.prepare
        writer.save_access_snapshot(second_rows)
        writer.finish
      end
      combined, both = read_snapshot(db, engine, cipher)
      check(both == rows + second_rows, "Second snapshot altered original records")
      second = combined - after
      check(second.size == 1 && second.first["engine"] == "rubyboard", "Unexpected second snapshot")
      before_remove = raw_history(db)
      remover = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
      rejects { remover.call.remove_access_snapshot(origin: "invalid") }
      rejects { remover.call.remove_access_snapshot(origin: "1" * 32) }
      rejects { remover.call.remove_access_snapshot(origin: selected, apply: stale_remove_approval) }
      count, remove_approval = remover.call.remove_access_snapshot(origin: selected)
      check(count == chunks.size && raw_history(db) == before_remove, "Removal trial changed protected evidence")
      rejects { remover.call.remove_access_snapshot(origin: selected, apply: "0" * 64) }
      rejects { remover.call.remove_access_snapshot(origin: second.first["origin"], apply: remove_approval) }
      check(raw_history(db) == before_remove, "Wrong removal approval changed history")
      removed_chunks, = remover.call.remove_access_snapshot(origin: selected, apply: remove_approval)
      check(removed_chunks == chunks.size, "Did not remove all selected snapshot parts")
      remaining, remaining_rows = read_snapshot(db, engine, cipher)
      check(remaining == [kept, *second] && remaining_rows == second_rows, "Removal changed other protected records")
      rejects { remover.call.remove_access_snapshot(origin: selected, apply: remove_approval) }
      check(native_state(db, tables) == before_native, "Snapshot removal changed native access")
      physical_tables = connection.query("SELECT table_name FROM information_schema.tables WHERE table_schema=DATABASE()").rows.flatten
      check(physical_tables.select { |table| table.start_with?(prefix) }.sort == (tables + ["rubyboard_history"]).map { |table| prefix + table }.sort,
        "Protected snapshot created native access tables")
      puts "#{origin} → #{engine}: #{rows.size} exact access records, #{chunks.size} chunks, encrypted rollback, wrong key/tamper rejection, prune, selective removal and untouched native ACLs passed"
    end
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
