#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa100 ruby test/ops/escaped_mail_subjects.rb
# Read stock table definitions only. All data lives in a new disposable schema.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_source"
require_relative "../../lib/board_move/native_target"

class SubjectPackage
  attr_reader :history_key, :rows
  def initialize(key)
    @history_key, @rows = key, []
  end
  def add(kind, **fields) = @rows << fields.transform_keys(&:to_s).merge("type" => kind)
  def add_history(*) = raise("Protected subject exposed as staff history")
end

class SubjectWriter < BoardMove::NativeTarget
  Accounts = Struct.new(:ids) do
    def guest?(*) = false
  end

  def install(rows, history, members)
    @accounts = Accounts.new(members.to_h { |id| [id, id] })
    @issues, @file_parents, @history = [], Set.new, history
    @inbox, @sent, @unread = Hash.new(0), Hash.new(0), Hash.new(0)
    @draft_links = BoardMove::NativeDraftLinks.new(@db, @engine, issue: method(:record_issue))
    rows.each { |row| message(row) }
    @issues
  end
end

class SubjectReader < BoardMove::NativeSource
  def exported(key, members)
    @package, @members = SubjectPackage.new(key), members
    @file_archive = BoardMove::NativeMailFileArchive::Reader.new(@db, @engine, issue: method(:issue), preserve: "no")
    history = BoardMove::NativeHistory.new(@db, @engine, @package)
    history.export(members: members, forums: Set.new, topics: Set.new, posts: Set.new, issue: method(:issue))
    messages(history)
    @package.rows.reject { |row| row["type"] == "issue" }.to_h { |row| [row.fetch("body"), row] }
  end
end

def check(condition, message)
  raise message unless condition
end

template, prefix = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic schema templates and a disposable local lab" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && prefix&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
check(conn.query("SELECT @@skip_networking").rows == [[1]], "Socket-only lab required")
schema = "rb_subject_test_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
    "smf20" => "s20", "smf21" => "smf" }.each do |engine, suffix|
    db = BoardTransfer::Database.new(conn, "#{engine}_")
    phpbb = engine.start_with?("phpbb")
    people, identifier, stamp, name, table, column, delivery, body = if phpbb
      %w[users user_id user_regdate username privmsgs message_subject privmsgs_to message_text]
    else
      %w[members id_member date_registered member_name personal_messages subject pm_recipients body]
    end
    [table, delivery].each do |part|
      db.query("CREATE TABLE {prefix}#{part} LIKE #{template}.#{prefix}#{suffix}_#{part}")
      db.query("ALTER TABLE {prefix}#{part} ENGINE=InnoDB")
    end
    db.query("CREATE TABLE {prefix}#{people} (#{identifier} INT PRIMARY KEY, #{stamp} INT, #{name} VARCHAR(80)) ENGINE=InnoDB")
    members = Set[10, 11, 12]
    members.each { |id| db.insert(people, identifier => id, stamp => 100 + id, name => "Member#{id}") }
    key = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    BoardMove::NativeHistoryStore.new(db, engine, key).prepare!
    db = BoardTransfer::Database.new(conn, "#{engine}_")
    now = Time.now.to_i
    original = "&" * 110
    seed = { "type" => "message", "sender" => 10, "recipient" => 11, "read" => true,
      "time" => now - 60, "imported_until" => now + 300 }
    rows = [original, "A & B", "Conversation", "", nil].each_with_index.map do |subject, i|
      seed.merge("id" => i + 1, "subject" => subject, "body" => "Fixture #{i}").compact
    end
    read = ->(allowed = members) { SubjectReader.new(db, engine).exported(key, allowed) }
    write = lambda do |input, prepared|
      history = BoardMove::NativeHistory.new(db, engine, SubjectPackage.new(key))
      history.prepare if prepared
      issues = SubjectWriter.new(db, engine).install(input, history, members)
      history.finish
      check(!issues.to_s.include?(original), "Review contained private data")
    end
    db.snapshot(write: true) do
      write.call(rows, false)
      check(read.call.empty?, "Unprepared destination installed letters with shorter source deadlines")
      write.call(rows.map { |row| row.except("imported_until") }, false)
      check(read.call.fetch("Fixture 0")["subject"] == "Conversation", "Unprepared ordinary destination recovered an original")
    end
    db.snapshot(write: true, commit: true) do
      write.call(rows, true)
      expected = ["Conversation", "A &amp; B", "Conversation", "Conversation", "Conversation"]
      actual = db.query("SELECT #{column} FROM {prefix}#{table} ORDER BY #{phpbb ? 'msg_id' : 'id_pm'}").rows.flatten
      check(actual == expected, "#{engine} changed live subjects")
      check(BoardMove::NativeHistoryStore.new(db, engine, key).read.count == 6, "Unexpected subject or durable deadline archive")
      letters = read.call
      check(letters.fetch("Fixture 0").values_at("type", "subject", "imported_until") == ["message", original, now + 300],
        "Escaped subject or deadline lost")
      check(letters.fetch("Fixture 1")["subject"] == "A & B", "Ordinary escaped subject changed")
      check(letters.fetch("Fixture 2").values_at("subject", "imported_until") == ["Conversation", now + 300], "Real fallback title or deadline changed")
      check(read.call(members - [11]).none? { |_, r| r["subject"] == original }, "Excluded recipient retained protected metadata")
      ["UPDATE {prefix}#{people} SET #{stamp}=42 WHERE #{identifier}=11",
       "UPDATE {prefix}#{table} SET #{column}='Changed'",
       "UPDATE {prefix}#{table} SET #{body}='Changed'",
       "UPDATE {prefix}#{delivery} SET #{identifier}=12 WHERE #{identifier}=11"].each do |change|
        db.query("SAVEPOINT subject_change")
        db.query(change)
        check(read.call.none? { |_, r| r["subject"] == original }, "Changed letter recovered protected subject")
        db.query("ROLLBACK TO SAVEPOINT subject_change")
      end
      check(read.call.fetch("Fixture 0")["subject"] == original, "Rollback damaged subject")
    end
    db.query("ALTER TABLE {prefix}#{table} MODIFY #{column} VARCHAR(255) CHARACTER SET utf8mb3 NOT NULL")
    db.snapshot(write: true) do
      write.call([seed.merge("id" => 99, "subject" => "🔆", "body" => "Encoding")], true)
      check(read.call.fetch("Encoding")["subject"] == "🔆", "Unrepresentable character lost")
      check(BoardMove::NativeHistoryStore.new(db, engine, key).read.count == 8, "Unexpected protected count after character conversion")
    end
    puts "#{engine}: SQL fallback, escaped and unrepresentable subjects, unchanged deadline, privacy and stale references passed"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
