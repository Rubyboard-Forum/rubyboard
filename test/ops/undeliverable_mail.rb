#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa100 ruby test/ops/undeliverable_mail.rb
# Only table definitions are read from the template. The test owns a new
# random schema, a throwaway history key and a small set of synthetic IDs.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_source"
require_relative "../../lib/board_move/native_target"
require_relative "../../lib/board_move/native_media"

def check(ok, message)
  raise message unless ok
end

def invalid!(reason)
  yield
  raise reason
rescue BoardMove::Invalid
  nil
end

class MailPackage
  attr_reader :history_key, :rows, :files
  def initialize(key)
    @history_key, @rows, @files = key, [], []
  end
  def add(kind, **fields)
    row = fields.transform_keys(&:to_s).merge("type" => kind)
    raise "Private contents in a report" if kind == "issue" && row.to_s.include?("PrivateFixture")
    @rows << row
  end
  def image(kind, bytes, **fields)
    raise "Private file changed media class" unless kind == "mail_file"
    @files << [bytes, fields]
  end
  def add_history(*) = raise("Private letter exposed to staff")
  def letters = rows.reject { |row| row["type"] == "issue" }
end

class MailWriter < BoardMove::NativeTarget
  Accounts = Struct.new(:ids) do
    def guest?(*) = false
  end

  def install(rows, key, files, people, prepare: true)
    @accounts = Accounts.new(people)
    @issues, @file_targets, @file_parents = [], {}, files.map { |row, _| row.fetch("mail") }.to_set
    @inbox, @sent, @unread = Hash.new(0), Hash.new(0), Hash.new(0)
    @draft_links = BoardMove::NativeDraftLinks.new(@db, @engine, issue: method(:record_issue))
    @file_archive = BoardMove::NativeMailFileArchive::Writer.new(@db, @engine, issue: method(:record_issue))
    @group_mail = BoardMove::NativeGroupMail.new(@db, @engine, issue: method(:record_issue))
    @history = BoardMove::NativeHistory.new(@db, @engine, MailPackage.new(key))
    @history.prepare if prepare
    rows.each { |row| message(row) }
    media = BoardMove::NativeMedia.new(@db, @engine, root: nil)
    files.each do |row, bytes|
      target = @file_targets[row["mail"]]
      raise "An undeliverable letter got native files" if target || media.add_mail_file(row, bytes, target, issue: method(:record_issue))
      @file_archive.save(@history, row, bytes)
    end
    @history.finish
    raise "Private contents in a write warning" if @issues.to_s.include?("PrivateFixture")
    [@issues, @inbox.values.sum, @sent.values.sum]
  end
end

class MailReader < BoardMove::NativeSource
  def recover(key, members)
    @package, @members = MailPackage.new(key), members
    @file_archive = BoardMove::NativeMailFileArchive::Reader.new(@db, @engine, issue: method(:issue))
    history = BoardMove::NativeHistory.new(@db, @engine, @package)
    history.export(members: members, forums: Set.new, topics: Set.new, posts: Set.new, issue: method(:issue), mail_files: @file_archive)
    messages(history)
    @file_archive.export(@package, history.mail_files, after: 90)
    @package
  end
end

template, prefix = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic schema templates and a disposable local lab" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && prefix&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
check(conn.query("SELECT @@skip_networking").rows == [[1]], "Socket-only lab required")
schema = "rb_undeliverable_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  ENV["PRESERVE_GROUP_MAIL"] = "yes"
  ENV["PRESERVE_DRAFTS"] = "no"
  { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
    "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }.each do |engine, suffix|
    db = BoardTransfer::Database.new(conn, "#{engine}_")
    phpbb, mybb = engine.start_with?("phpbb"), engine == "mybb18"
    people, identifier, stamp, name, table, column, delivery = if phpbb
      %w[users user_id user_regdate username privmsgs message_text privmsgs_to]
    elsif mybb
      %w[users uid regdate username privatemessages message]
    else
      %w[members id_member date_registered member_name personal_messages body pm_recipients]
    end
    [table, delivery].compact.each do |part|
      db.query("CREATE TABLE {prefix}#{part} LIKE #{template}.#{prefix}#{suffix}_#{part}")
      db.query("ALTER TABLE {prefix}#{part} ENGINE=InnoDB")
    end
    # Also exercise a body the legacy destination encoding cannot store.
    db.query("ALTER TABLE {prefix}#{table} MODIFY #{column} MEDIUMTEXT CHARACTER SET utf8mb3 NOT NULL") if phpbb
    db.query("CREATE TABLE {prefix}#{people} (#{identifier} INT PRIMARY KEY, #{stamp} INT, #{name} VARCHAR(80)) ENGINE=InnoDB")
    mapping = { 1 => 11, 2 => 12, 3 => 13, 4 => 14 }
    members = mapping.values.to_set
    members.each { |id| db.insert(people, identifier => id, stamp => 100 + id, name => "Member#{id}") }
    key = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    store = -> { BoardMove::NativeHistoryStore.new(db, engine, key) }
    store.call.prepare!
    db = BoardTransfer::Database.new(conn, "#{engine}_")
    now = Time.now.to_i
    common = { "id" => 1, "sender" => 1, "time" => now - 60, "imported_until" => now + 3600 }
    direct = common.merge("type" => "message", "recipient" => 2, "read" => true, "read_at" => now - 15,
      "body" => "PrivateFixture-direct " + (phpbb ? "🔆" : "&" * 20_000), "subject" => "PrivateFixture heading")
    regular = direct.except("read_at", "imported_until").merge("id" => 7, "body" => "Normal", "subject" => "Ordinary")
    item = common.merge("type" => "mail_item", "sent" => !phpbb, "subject" => "PrivateFixture filed",
      "body" => "PrivateFixture-letter " + (phpbb || mybb ? "é" : "&" * 20_000), "recipients" => [
        { "member" => phpbb ? 1 : 2, "kept" => true, "read" => true, "blind" => mybb, "replied" => true,
          "inbox" => false, "labels" => ["PrivateFixture Filed"] },
        { "member" => 3, "kept" => false, "read" => false, "blind" => true },
        { "member" => 4, "kept" => true, "read" => false, "blind" => true }
      ])
    item["sent_labels"] = ["Out"] if item["sent"]
    group = item.merge("id" => 9, "body" => "Group", "groups" => [{ "name" => "Old group", "retired" => true, "blind" => true }])
    bytes = ("\0abc" * 100_000).b
    file = { "type" => "mail_file", "id" => 3, "mail" => 1, "time" => now - 60, "released" => true,
      "name" => "PrivateFixture.bin", "comment" => "PrivateFixture note" }
    files = [[file, bytes]]
    write = lambda do |rows, attachments = [], prepare: true|
      MailWriter.new(db, engine).install(rows, key, attachments, mapping, prepare: prepare)
    end
    read = ->(allowed = members) { MailReader.new(db, engine).recover(key, allowed) }
    count = -> { db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0,0) }
    ENV.delete("PRESERVE_UNDELIVERABLE_MAIL")
    ENV["PRESERVE_MAIL_FILES"] = "yes"
    db.snapshot(write: true) do
      write.call([item, direct], files)
      check(store.call.read.count.zero? && count.call.zero?, "Opt-out created a letter")
      ENV["PRESERVE_UNDELIVERABLE_MAIL"] = "maybe"
      invalid!("Invalid flag accepted") { write.call([item]) }
      ENV["PRESERVE_UNDELIVERABLE_MAIL"] = "yes"
      invalid!("Unprepared write accepted") { write.call([item.except("imported_until")], prepare: false) }
      ENV["PRESERVE_MAIL_FILES"] = "no"
      write.call([item], files)
      check(store.call.read.count.zero?, "File opt-out split an undeliverable letter")
      ENV["PRESERVE_MAIL_FILES"] = "yes"
      write.call([item.merge("body" => "\x01" + item["body"])])
      write.call([item.merge("subject" => "Bad\nline")])
      write.call([item.merge("imported_until" => now - 2)])
      invalid!("Duplicate participant accepted") { write.call([item.merge("recipients" => item["recipients"] * 2)]) }
      check(store.call.read.count.zero? && count.call.zero?, "Invalid mail preserved")
      _, inbox, sent = write.call([item, direct], files)
      check([inbox, sent, count.call] == [0,0,0], "Protected return caused a native delivery")
      check(store.call.read.count == 5, "Letter, direct message or two-part attachment missing during trial")
    end
    check(store.call.read.count.zero? && count.call.zero?, "Trial failed to roll back")
    db.snapshot(write: true, commit: true) do
      _, inbox, sent = write.call([regular, group, item, direct], files)
      check([inbox, sent] == [1,1] && count.call == (mybb ? 2 : 1), "Changed native delivery counts")
      if delivery
        check(db.query("SELECT COUNT(*) FROM {prefix}#{delivery}").rows == [[phpbb ? 2 : 1]], "Extra delivery")
      end
      sealed = []
      store.call.read { |r| sealed << r }
      expected_kinds = { "group_mail" => 1, "undeliverable_mail" => 2, "mail_file_head" => 1, "mail_file_part" => 2 }
      expected_kinds["mail_deadline"] = 1
      check(sealed.map { |r| r["kind"] }.tally == expected_kinds, "Unexpected history")
      check(db.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.none? { |s| s.include?("PrivateFixture") },
        "History stored private text in plaintext")
      head = sealed.find { |r| r["kind"] == "undeliverable_mail" }
      invalid!("Deadline alteration accepted") { BoardMove::HistoryRecord.validate!(head.merge("expires" => now + 4000)) }
      invalid!("Direct/letter substitution accepted") { BoardMove::HistoryRecord.validate!(head.merge("table" => "message")) }
      result = read.call
      check(result.letters.map { |r| r["id"] }.uniq.size == 4, "Assigned IDs collide")
      ordinary, retired, envelope, message = result.letters
      check(ordinary["body"] == "Normal" && retired["body"] == "Group", "Ordinary or group mail changed")
      expected = BoardMove::MailItem.remap(item) { |m| mapping.fetch(m) }
      check(envelope.except("id") == expected.except("id"), "Wrong copy, header, flags or folder")
      check(message.except("id") == direct.except("id").merge("sender" => 11, "recipient" => 12), "Wrong direct message")
      check(result.files == [[bytes, { id: 91, mail: envelope["id"], name: file["name"], time: now - 60,
        comment: file["comment"], released: false }]], "File did not return held with correct owner and bytes")
      ENV["PRESERVE_UNDELIVERABLE_MAIL"] = "no"
      suppressed = read.call
      check(suppressed.files.empty? && suppressed.letters.size == 2 &&
        suppressed.rows.any? { |r| r["reason"].to_s.include?("PRESERVE_UNDELIVERABLE_MAIL") }, "Read opt-out failed")
      ENV["PRESERVE_UNDELIVERABLE_MAIL"] = "yes"
      ENV["PRESERVE_MAIL_FILES"] = "no"
      check(read.call.files.empty?, "File read opt-out failed")
      ENV["PRESERVE_MAIL_FILES"] = "yes"
      [11, 13, 14].each do |member|
        excluded = read.call(members - [member])
        check(excluded.files.empty? && excluded.letters.none? { |r| r["body"] == item["body"] }, "Excluded member restored")
        db.query("SAVEPOINT identity_change")
        db.query("UPDATE {prefix}#{people} SET #{stamp}=42 WHERE #{identifier}=#{member}")
        changed = read.call
        check(changed.files.empty? && changed.letters.none? { |r| r["body"] == item["body"] }, "Reused identity restored")
        db.query("ROLLBACK TO SAVEPOINT identity_change")
      end
      db.query("SAVEPOINT damaged")
      db.query("UPDATE {prefix}rubyboard_history SET entry='invalid' WHERE seq=1")
      invalid!("Unauthenticated record accepted") { read.call }
      db.query("ROLLBACK TO SAVEPOINT damaged")

      # Model an earlier successful move which has since expired. No native
      # inbox row can be used to renew this letter on the return trip.
      history = BoardMove::NativeHistory.new(db, engine, MailPackage.new(key))
      history.prepare
      past = expected.merge("id" => 34, "time" => now - 500, "imported_until" => now - 5)
      history.save_undeliverable_mail(past, signature: head.dig("data", "participants"))
      history.save_mail_file(file.merge("mail" => 34, "time" => past["time"]),
        bytes: bytes, binding: JSON.generate("undeliverable" => history.mail_origin),
        sender: past["sender"], expires: past["imported_until"])
      history.finish
      current = read.call
      check(current.files == result.files && current.letters == result.letters, "An expired letter or file returned")
    end
    removed, approval = store.call.prune
    check(removed == 4 && store.call.prune(apply: approval).first == 4, "Prune did not remove the expired letter and file together")
    db.snapshot(write: false) do
      current = read.call
      check(current.letters.size == 4 && current.files.one?, "Pruning affected unrelated records")
    end
    puts "#{engine}: opt-in, trial rollback, ordinary/group coexistence, protected return, held files, deadlines, ownership and mailbox counts passed"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
