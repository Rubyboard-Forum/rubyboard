#!/usr/bin/env ruby
# Disposable socket-only MariaDB. Only empty account table definitions are
# taken from the synthetic templates. No existing board contents are read.
require "trilogy"
require "tmpdir"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_history_store"
require_relative "../../lib/board_move/native_member_notes"

template, root = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic tables and a private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && root&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Network must be off" unless conn.query("SELECT @@skip_networking").rows == [[1]]

def check(condition, message)
  raise message unless condition
end

class CollectedNotes
  attr_reader :history_key, :rows

  def initialize(cipher)
    @history_key = cipher
    @rows = []
  end

  def add_history(row, preserved:)
    raise "Expected preserved original" unless preserved
    @rows << row
  end
end

def read_notes(db, engine, cipher, members)
  writer = CollectedNotes.new(cipher)
  adapter = BoardMove::NativeMemberNotes.new(db, engine)
  issues = []
  issue = ->(*args) { issues << args }
  db.snapshot do
    BoardMove::NativeHistoryStore.new(db, engine, cipher).read do |binding|
      record = adapter.retained(binding, members: members, issue: issue)
      writer.add_history(record, preserved: true) if record
    end
    adapter.capture(writer, members: members, issue: issue)
  end
  [writer.rows, issues]
end

def move(db, engine, cipher, accounts, rows, commit:)
  db.snapshot(write: true, commit: commit) do
    adapter = BoardMove::NativeMemberNotes.new(db, engine)
    store = BoardMove::NativeHistoryStore.new(db, engine, cipher).read(writing: true)
    rows.each { |row| adapter.write(row, accounts: accounts, store: store, issue: ->(*) {}) }
    store.finish
    [adapter.approval_input, adapter.restorations]
  end
end

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
schema = "rb_notes_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
  profiles.each do |engine, suffix|
    db = BoardTransfer::Database.new(conn, "fixture#{suffix}_")
    table, id, name = engine.start_with?("smf") ? %w[members id_member member_name] :
      (engine == "mybb18" ? %w[users uid username] : %w[users user_id username])
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{root}#{suffix}_#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB, AUTO_INCREMENT=70")
    BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
    db = BoardTransfer::Database.new(conn, "fixture#{suffix}_")
    accounts = BoardMove::NativeAccounts.new(db, engine, "b" * 64)
    [3, 5].each do |owner|
      accounts.add("id" => owner, "time" => 1_658_000_000, "name" => "Writer#{owner}", "signature" => "", "status" => "active")
    end
    member, second = accounts.ids.values_at(3, 5)
    origin = SecureRandom.hex(16)
    notes = ["Private writing ☃ & <a> ☀\r\n", "Staff-only discussion", "p" * 60_001]
    originals = [3, 3, 5].zip([*BoardMove::MemberNotes::KINDS, BoardMove::MemberNotes::PAD], notes).map do |owner, kind, body|
      BoardMove::MemberNotes.build(engine: "mybb18", origin: origin, original_id: owner, member: owner, kind: kind, body: body)
    end
    ENV.update("RESTORE_NOTEPADS" => "yes", "RESTORE_STAFF_NOTES" => "no",
      "PRESERVE_NOTEPADS" => "yes", "PRESERVE_STAFF_NOTES" => "yes")
    trial = move(db, engine, cipher, accounts, originals, commit: false)
    check(read_notes(db, engine, cipher, [member, second]).first.empty?, "Trial left a note")
    if engine == "mybb18"
      check(trial.last == { "member_notepad" => { inserted: 1, skipped: 1 } }, "Unexpected trial")
      ENV["RESTORE_STAFF_NOTES"] = "yes"
      changed = move(db, engine, cipher, accounts, originals, commit: false)
      check(changed.first != trial.first && changed.last["member_staff_note"][:inserted] == 1, "Missing approval decision")
      ENV["RESTORE_STAFF_NOTES"] = "no"
    end
    begin
      move(db, engine, cipher, accounts, originals + [originals.first], commit: false)
      raise "Duplicate accepted"
    rescue BoardMove::Invalid
      check(read_notes(db, engine, cipher, [member, second]).first.empty?, "Failed move left a note")
    end
    check(trial == move(db, engine, cipher, accounts, originals, commit: true), "Unstable approvals")
    current, issues = read_notes(db, engine, cipher, [member, second])
    mapped = originals.map { |row| row.merge("member" => accounts.ids.fetch(row["member"])) }
    check(issues.empty? && current == mapped, "Originals failed to return")
    check(read_notes(db, engine, cipher, [second]).first == [mapped.last], "Excluded account returned")
    if engine == "mybb18"
      check(db.query("SELECT notepad,usernotes FROM {prefix}users ORDER BY uid").rows == [[notes[0], ""], ["", ""]], "Audience crossed")
      db.update(table, id, member, notepad: "Edited")
      current, issues = read_notes(db, engine, cipher, [member])
      check(current.size == 2 && current.last.dig("data", "text") == "Edited" && current.first == mapped[1], "Ignored native edit")
      db.update(table, id, member, notepad: "")
      check(read_notes(db, engine, cipher, [member]).first == [mapped[1]], "Resurrected cleared pad")
    end
    db.update(table, id, member, name => "Reassigned")
    check(read_notes(db, engine, cipher, [member]).first.empty?, "Changed account recovered earlier notes")
    puts "#{engine} verified mapped personal and staff notes, rollback, private return, duplicates, missing and changed owners"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
