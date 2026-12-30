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
require_relative "../../lib/board_move/native_history"

template, root = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic tables and a private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && root&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Network must be off" unless conn.query("SELECT @@skip_networking").rows == [[1]]

def check(condition, message)
  raise message unless condition
end

class VisibilityPackage
  attr_reader :history_key, :rows, :issues

  def initialize(cipher)
    @history_key = cipher
    @rows = []
    @issues = []
  end

  def add_history(row, preserved:)
    raise "Missing visibility archive key" unless preserved && history_key
    BoardMove::HistoryRecord.validate!(row)
    @rows << row
  end

  def issue(kind, id, reason)
    @issues << [kind, id, reason]
  end
end

def read_visibility(db, engine, cipher, members)
  pkg = VisibilityPackage.new(cipher)
  history = BoardMove::NativeHistory.new(db, engine, pkg)
  history.export(members: members.to_set, forums: Set.new, topics: Set.new, posts: Set.new, issue: pkg.method(:issue))
  pkg
end

def write_visibility(db, engine, cipher, accounts, rows, commit: false)
  db.snapshot(write: true, commit: commit) do
    pkg = VisibilityPackage.new(cipher)
    history = BoardMove::NativeHistory.new(db, engine, pkg)
    history.prepare
    rows.each do |row|
      history.write(row, accounts: accounts, forums: {}, topics: {}, posts: {}, issue: pkg.method(:issue))
    end
    history.finish
  end
end

def refuse
  yield
  raise "Expected a rejected migration"
rescue BoardMove::Invalid
end

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
schema = "rb_visibility59_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
  profiles.each_with_index do |(engine, suffix), index|
    table, id, email, name, defaults = case engine
    when "mybb18" then ["users", "uid", "email", "username", { "invisible" => 1, "hideemail" => 1 }]
    when "smf20", "smf21" then ["members", "id_member", "email_address", "member_name", { "show_online" => 0 }]
    else ["users", "user_id", "user_email", "username", { "user_allow_viewonline" => 0, "user_allow_viewemail" => 0 }]
    end
    prefix = "visibility#{suffix}_"
    db = BoardTransfer::Database.new(conn, prefix)
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{root}#{suffix}_#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB, AUTO_INCREMENT=70")
    source = BoardMove::NativeAccounts.new(db, engine, "b" * 64)
    [3, 5].each do |owner|
      source.add("id" => owner, "time" => 1_658_000_000, "name" => "Source#{owner}", "signature" => "", "status" => "active")
      check(db.query("SELECT #{defaults.keys.join(",")} FROM {prefix}#{table} WHERE #{id}=#{source.ids[owner]}").rows == [defaults.values],
        "#{engine} did not start private")
      db.update(table, id, source.ids[owner], email => "fake#{owner}@local.test")
    end
    ids = source.ids.values
    public_flags = defaults.transform_values { |v| 1 - v }
    db.update(table, id, ids.first, public_flags)
    ENV["PRESERVE_VISIBILITY"] = "no"
    check(read_visibility(db, engine, cipher, ids).rows.empty?, "Capture without opt-in")
    ENV["PRESERVE_VISIBILITY"] = "yes"
    originals = read_visibility(db, engine, cipher, ids).rows
    check(originals.map { |r| r["data"] } == [public_flags, defaults], "#{engine} wrong original flags")
    db.snapshot(write: true) do
      db.update(table, id, ids.first, defaults.keys.first => 2)
      result = read_visibility(db, engine, cipher, ids)
      check(result.rows.map { |r| r["id"] } == [ids.last], "Malformed value interpreted")
      check(result.issues.any? { |kind, _, _| kind == "member_visibility" }, "Silent omission")
    end

    # Exercise cross-engine history as well as native source capture.
    other = profiles.keys[(index + 1) % profiles.size]
    originals.last["engine"] = other
    originals.last["data"] = BoardMove::MemberVisibility.private_defaults(other)
    BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
    db = BoardTransfer::Database.new(conn, prefix)
    target = BoardMove::NativeAccounts.new(db, engine, "c" * 64)
    ids.each do |owner|
      target.add("id" => owner, "time" => 1_658_000_000, "name" => "Target#{owner}", "signature" => "", "status" => "active")
    end
    members = target.ids.values
    write_visibility(db, engine, cipher, target, originals)
    check(read_visibility(db, engine, cipher, members).rows.empty?, "Rollback retained destination defaults")
    refuse { write_visibility(db, engine, cipher, target, originals + [originals.first]) }
    write_visibility(db, engine, cipher, target, originals, commit: true)
    expected = originals.map { |row| row.merge("member" => target.ids.fetch(row["member"])) }
    check(read_visibility(db, engine, cipher, members).rows == expected, "Duplicate recapture")
    ENV["PRESERVE_VISIBILITY"] = "no"
    check(read_visibility(db, engine, cipher, members).rows == expected, "Altered encrypted originals")
    check(read_visibility(db, engine, cipher, members.last(1)).rows == expected.last(1), "Excluded owner")
    [public_flags, { name => "Reassigned" }, { email => "changed@local.test" }, nil].each do |change|
      db.snapshot(write: true) do
        if change
          db.update(table, id, members.first, change)
        else
          db.query("DELETE FROM {prefix}#{table} WHERE #{id}=#{members.first}")
        end
        result = read_visibility(db, engine, cipher, members)
        check(result.rows == expected.last(1), "Stale owner or changed visibility")
        check(result.issues.any? { |kind, _, _| kind == "member_visibility" }, "Unexplained omission")
      end
    end
    store = BoardMove::NativeHistoryStore.new(db, engine, cipher)
    count, approval = db.snapshot(write: true) { store.remove_profile(member: members.first) }
    check(count == 1, "Wrong removal scope")
    refuse { db.snapshot(write: true) { store.remove_profile(member: members.last, apply: approval) } }
    db.snapshot(write: true, commit: true) { store.remove_profile(member: members.first, apply: approval) }
    ENV["PRESERVE_VISIBILITY"] = "yes"
    check(read_visibility(db, engine, cipher, members).rows == expected.last(1), "Recreated a removed choice")
    puts "#{engine}: visibility capture, safe destination, cross-profile return, conflicts and removal passed"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
