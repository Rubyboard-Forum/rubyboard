#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes MYBB_ROOT=/local/mybb ruby test/ops/mybb_mail_subjects.rb
# Uses the stock MyBB SQL definition and an otherwise empty socket-only lab.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"

def check(condition, message)
  raise message unless condition
end

def reject
  yield
  raise "Expected protected subject refusal"
rescue BoardMove::Invalid
end

abort "A disposable socket-only lab is required" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
ddl = File.read(File.join(ENV.fetch("MYBB_ROOT"), "install/resources/mysql_db_tables.php"))
table = ddl[/CREATE TABLE mybb_privatemessages \(.*?\) ENGINE=MyISAM;/m]
check(table&.include?("subject varchar(120)"), "Expected the MyBB 1.8 PM schema")
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
check(conn.query("SELECT @@skip_networking").rows == [[1]], "Socket-only lab required")
schema = "rb_mail_test_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  db = BoardTransfer::Database.new(conn, "mybb_")
  db.query(table.sub("ENGINE=MyISAM", "ENGINE=InnoDB"))
  db.query("CREATE TABLE {prefix}users(uid INT PRIMARY KEY, regdate INT, username VARCHAR(80)) ENGINE=InnoDB")
  members = Set[1, 2, 3, 4]
  members.each { |id| db.insert("users", uid: id, regdate: 1000 + id, username: "Synthetic#{id}") }
  engine = "mybb18"
  key = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
  package = Struct.new(:history_key).new(key)
  BoardMove::NativeHistoryStore.new(db, engine, key).prepare!
  db = BoardTransfer::Database.new(conn, "mybb_")
  adapter = BoardMove::MailItem.adapter(db, engine)
  source = BoardTransfer::Source.new(db, engine)
  issue = ->(*) {}
  now = Time.now.to_i
  subject = "Cámara " + "🎞" * 123
  delivery = ->(id, blind) { { "member" => id, "blind" => blind, "kept" => true, "read" => false } }
  mail = { "type" => "mail_item", "id" => 1, "sender" => 1, "time" => now - 60, "body" => "Body",
    "subject" => subject, "sent" => true, "recipients" => [delivery.call(2, false), delivery.call(3, true)], "imported_until" => now + 300 }
  expires = mail["imported_until"]
  # Two identical sends, two distinct originals with the same fallback and
  # an unrelated native letter share every column used to group MyBB rows.
  # Use only the currently present IDs when comparing the copies.
  db.snapshot(write: true) do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    expected = {}
    letters = ["Conversation", "Conversation", subject, subject + " B"]
    letters.each_with_index do |original, i|
      deadline = expires + i
      item = mail.merge("id" => 10 + i, "subject" => original, "imported_until" => deadline)
      check(adapter.write(item, subject: "Conversation", issue: issue), "MyBB refused a repeated send")
      copies = adapter.written_ids
      check(history.save_mail_deadline(item, ids: copies, expires: deadline), "Failed to bind repeated send")
      archived = original != "Conversation"
      if archived
        check(history.save_mail_subject(item, ids: copies, expires: deadline), "Failed to preserve repeated fallback")
      end
      expected[copies] = [[:matched, deadline], ([original, deadline] if archived)]
    end
    history.finish
    native = mail.except("imported_until").merge("id" => 15, "subject" => "Conversation")
    check(adapter.write(native, subject: "Conversation", issue: issue), "MyBB refused a native send")
    expected[adapter.written_ids] = [[:unbound, nil], nil]
    recovered = lambda do
      reader = BoardMove::NativeHistory.new(db, engine, package)
      reader.export(members: members, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
      probe = BoardMove::MailItem.adapter(db, engine)
      probe.copy_set = reader.method(:mybb_copy_set)
      found = {}
      probe.read(members: members, decode: source.method(:decode), plain: source.method(:plain_text), issue: issue) do |row|
        current = probe.current_ids
        check(!found.key?(current), "Returned the same copies twice")
        found[current] = [reader.recover_mail_deadline(row, ids: current), reader.recover_mail_subject(row, ids: current)]
      end
      found
    end
    check(recovered.call == expected, "Identical sends lost a native copy, cutoff or original subject")
    first, second = expected.keys
    db.query("DELETE FROM {prefix}privatemessages WHERE pmid=#{first.first}")
    expected[first.drop(1)] = expected.delete(first)
    check(recovered.call == expected, "Deleting one sent copy affected another send")
    db.query("UPDATE {prefix}privatemessages SET message='Edited' WHERE pmid=#{second.last}")
    altered = recovered.call
    expected.delete(second)
    expected.each { |ids, entry| check(altered.delete(ids) == entry, "An independent send was changed") }
    check(altered.keys.flatten.sort == second.sort && altered.values.all? { |entry| entry == [[:ambiguous, nil], nil] },
      "An inconsistent letter borrowed a different cutoff or subject")
    puts "MyBB same-second sends, protected fallback subjects, independent native copies, deletion and edited bodies passed."
  end
  ids = nil
  read = lambda do |allowed = members|
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.export(members: allowed, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
    rows = []
    adapter.read(members: allowed, decode: source.method(:decode), plain: source.method(:plain_text), issue: issue) do |row|
      rows << [row, history.recover_mail_subject(row, ids: adapter.current_ids)]
    end
    rows
  end
  db.snapshot(write: true, commit: true) do
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    check(adapter.write(mail, subject: "Conversation", issue: issue), "MyBB refused the fallback")
    ids = adapter.written_ids
    check(history.save_mail_subject(mail, ids: ids, expires: expires), "Cannot preserve the subject")
    reject { history.save_mail_subject(mail, ids: ids, expires: expires + 100) }
    history.finish
  end
  sent, public_copy, blind_copy = ids
  subjects = db.query("SELECT subject FROM {prefix}privatemessages ORDER BY pmid").rows
  check(subjects == [["Conversation"]] * 3, "Native mailbox has unexpected subjects")
  check(db.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.none? { |s| s.include?("Cámara") }, "Subject in cleartext")
  db.snapshot(write: true, commit: true) do
    check(read.call.map(&:last) == [[subject, expires]], "Exact unchanged subject and deadline were not returned")
    check(read.call(members - [2]).none?(&:last), "Excluded recipient gained a recovered subject")
    check(read.call(members - [1]).empty?, "Excluded sender survived")
    original = nil
    BoardMove::NativeHistoryStore.new(db, engine, key).read { |row| original = row }
    reject { BoardMove::HistoryRecord.validate!(original.except("expires")) }
    reject { BoardMove::HistoryRecord.validate!(original.merge("id" => 100)) }
    reject { BoardMove::HistoryRecord.validate!(original.merge("data" => original["data"].merge("subject" => "bad\nline"))) }
    change = lambda do |&block|
      db.query("SAVEPOINT change_subject")
      block.call
      db.query("ROLLBACK TO SAVEPOINT change_subject")
    end
    change.call do
      db.update("privatemessages", "pmid", public_copy, status: 1)
      row, saved = read.call.first
      check(row["recipients"].first["read"] && saved == [subject, expires], "Reading mail changed the subject")
    end
    change.call do
      db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{sent},#{blind_copy})")
      row, saved = read.call.first
      check(!row["sent"] && row["recipients"] == [delivery.call(2, false)] && saved == [subject, expires],
        "Removed sender or BCC reappeared, or safe remaining copy lost its subject")
    end
    [1, 2, 3].each do |uid|
      change.call do
        db.update("users", "uid", uid, regdate: 9000)
        check(read.call.none?(&:last), "Reused participant ID inherited a subject")
      end
    end
    ["subject='Revised'", "message='Replaced'", "fromid=4", "dateline=42"].each do |sql|
      change.call do
        db.query("UPDATE {prefix}privatemessages SET #{sql}")
        check(read.call.none?(&:last), "Changed letter inherited a subject")
      end
    end
    change.call do
      db.update("privatemessages", "pmid", blind_copy, uid: 4, toid: 4,
        recipients: BoardMove::MybbMail::AddressList.dump([2], [4]))
      check(read.call.none?(&:last), "New reader received a protected subject")
    end
    change.call do
      db.query("DELETE FROM {prefix}privatemessages")
      check(read.call.empty?, "Archived subject recreated a letter")
    end
    change.call do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      history.save_mail_subject(mail.merge("subject" => "Conflicting"), ids: ids, expires: expires)
      history.finish
      check(read.call.none?(&:last), "Overlapping subject claims were treated as unique")
    end
    # Model a previously sealed letter past its deadline without changing
    # the system clock or touching the first, still-current letter.
    old = mail.merge("id" => 2, "time" => now - 120, "imported_until" => now - 1)
    history = BoardMove::NativeHistory.new(db, engine, package)
    history.prepare
    check(adapter.write(old, subject: "Conversation", issue: issue), "MyBB refused the elapsed fixture")
    history.save_mail_subject(old, ids: adapter.written_ids, expires: now - 1)
    history.finish
    check(read.call.map(&:last) == [[nil, now - 1], [subject, expires]], "Elapsed subject or deadline was returned incorrectly")
  end
  store = BoardMove::NativeHistoryStore.new(db, engine, key)
  count, approval = store.prune
  check(count == 1, "Expired subject not selected for pruning")
  store.prune(apply: approval)
  db.snapshot do
    check(read.call.map(&:last) == [nil, [subject, expires]], "Pruning affected unrelated subjects")
  end
  puts "MyBB private subject return passed. SQL fallback, exact deadline, identity, audience, malformed and ambiguous records verified."
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
