#!/usr/bin/env ruby
# Direct synthetic mailbox schema tests independent of common move validation.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_mail"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB mailbox prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,40}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")


def check(value, message)
  raise message unless value
end

def seed_message(db, engine, subject, to, bcc = "")
  text = "Retained café &amp; text"
  text = "<t>#{text}</t>" if %w[phpbb32 phpbb33].include?(engine)
  db.insert("privmsgs", author_id: 10, message_time: Time.now.to_i - 60, message_subject: subject,
    message_text: text, to_address: to, bcc_address: bcc)
end

def seed_copy(db, message, member, folder, unread: 0, deleted: 0, replied: 0, forwarded: 0)
  db.insert("privmsgs_to", msg_id: message, author_id: 10, user_id: member, folder_id: folder,
    pm_unread: unread, pm_deleted: deleted, pm_new: [-4, -3].include?(folder) ? 1 : 0,
    pm_replied: replied, pm_forwarded: forwarded)
end

def source_rows(db, engine, issue)
  source = BoardTransfer::Source.new(db, engine)
  BoardMove::PhpbbMail.new(db, engine).read(members: Set[10, 11, 12, 13], decode: source.method(:decode),
    plain: source.method(:plain_text), issue: issue).to_a
end

def recipient(member, blind: false, kept: true, read: false, **metadata)
  { "member" => member, "blind" => blind, "kept" => kept, "read" => read }.merge(metadata.transform_keys(&:to_s))
end

def envelope(id, recipients, sent: true, **metadata)
  { "id" => id, "sender" => 10, "sent" => sent, "recipients" => recipients,
    "time" => Time.now.to_i - 50, "body" => "Retained destination café & text" }.merge(metadata.transform_keys(&:to_s))
end

def written_row(db, subject)
  check(subject.match?(/\A[A-Za-z0-9 ]+\z/), "Invalid fixture subject")
  id, to, bcc = db.query("SELECT msg_id,to_address,bcc_address FROM {prefix}privmsgs WHERE message_subject='#{subject}'").rows.first
  native = db.query("SELECT user_id,folder_id,pm_unread,pm_new,pm_deleted,pm_replied,pm_forwarded FROM {prefix}privmsgs_to WHERE msg_id=#{id} ORDER BY user_id,folder_id").rows
  [id, to, bcc, native]
end

begin
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Mailbox test prefix already exists")
  charset = engine == "phpbb30" ? "utf8mb3" : "utf8mb4"
  db.query(<<~SQL)
    CREATE TABLE {prefix}privmsgs (
      msg_id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY, author_id INT UNSIGNED NOT NULL, message_time INT UNSIGNED NOT NULL,
      message_text MEDIUMTEXT NOT NULL, bbcode_uid VARCHAR(8) DEFAULT '', message_subject VARCHAR(255) NOT NULL,
      to_address TEXT NOT NULL, bcc_address TEXT NOT NULL, message_attachment TINYINT DEFAULT 0,
      enable_bbcode TINYINT DEFAULT 0, enable_smilies TINYINT DEFAULT 0, enable_magic_url TINYINT DEFAULT 0, enable_sig TINYINT DEFAULT 0
    ) ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}privmsgs_to (
      msg_id INT UNSIGNED NOT NULL, author_id INT UNSIGNED NOT NULL, user_id INT UNSIGNED NOT NULL, folder_id INT NOT NULL,
      pm_unread TINYINT DEFAULT 1, pm_deleted TINYINT DEFAULT 0, pm_new TINYINT DEFAULT 1,
      pm_replied TINYINT DEFAULT 0, pm_forwarded TINYINT DEFAULT 0, KEY msg_id (msg_id), KEY usr_fldr_id (user_id,folder_id)
    ) ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}privmsgs_folder (
      folder_id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY, user_id INT UNSIGNED NOT NULL, folder_name VARCHAR(255) NOT NULL,
      pm_count INT UNSIGNED DEFAULT 0, KEY user_id (user_id)
    ) ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query("CREATE TABLE {prefix}groups (group_id INT UNSIGNED PRIMARY KEY, group_name VARCHAR(255) NOT NULL)")
  db.query("CREATE TABLE {prefix}user_group (group_id INT UNSIGNED NOT NULL, user_id INT UNSIGNED NOT NULL, user_pending TINYINT DEFAULT 0)")
  db = BoardTransfer::Database.new(connection, prefix)
  db.insert("groups", group_id: 2, group_name: "Current group")
  db.insert("groups", group_id: 3, group_name: "Blind group")
  db.insert("user_group", group_id: 2, user_id: 13) # no delivery row; never infer access
  db.insert("user_group", group_id: 3, user_id: 13) # membership alone cannot expand BCC
  sent_folder = db.insert("privmsgs_folder", user_id: 10, folder_name: "Sent &amp; café", pm_count: 1)
  received_folder = db.insert("privmsgs_folder", user_id: 11, folder_name: "Receipts &lt;private&gt;", pm_count: 1)
  wrong_folder = db.insert("privmsgs_folder", user_id: 12, folder_name: "Someone else's private label", pm_count: 0)
  invalid_folder = db.insert("privmsgs_folder", user_id: 11, folder_name: "Invalid\u0001label", pm_count: 1)
  blank_folder = db.insert("privmsgs_folder", user_id: 11, folder_name: "\u00a0", pm_count: 1)

  mixed = seed_message(db, engine, "Mixed groups", "u_11:g_2", "g_3")
  seed_copy(db, mixed, 10, -1)
  seed_copy(db, mixed, 11, 0, unread: 1)
  seed_copy(db, mixed, 12, 0, replied: 1, forwarded: 1) # retained recipient no longer in group
  sent_only = seed_message(db, engine, "Group sent only", "g_2")
  seed_copy(db, sent_only, 10, -1)
  received_only = seed_message(db, engine, "Group received only", "g_2")
  seed_copy(db, received_only, 12, 0)
  deleted_and_held = seed_message(db, engine, "Absent group copies", "g_2")
  seed_copy(db, deleted_and_held, 10, -1)
  seed_copy(db, deleted_and_held, 11, received_folder, deleted: 1, replied: 1, forwarded: 1)
  seed_copy(db, deleted_and_held, 12, -3, unread: 1)
  seed_copy(db, deleted_and_held, 99, 0)
  self_delivered = seed_message(db, engine, "Group self delivered", "g_2")
  seed_copy(db, self_delivered, 10, -1)
  seed_copy(db, self_delivered, 10, 0, unread: 1)
  ambiguous = seed_message(db, engine, "Ambiguous group sender", "g_2")
  seed_copy(db, ambiguous, 10, sent_folder)
  seed_copy(db, ambiguous, 12, 0)
  partial = seed_message(db, engine, "Unknown mixed group", "u_11:g_2:g_99")
  seed_copy(db, partial, 10, -1)
  seed_copy(db, partial, 11, 0)
  seed_copy(db, partial, 12, 0)
  unknown = seed_message(db, engine, "Unknown only group", "g_99")
  seed_copy(db, unknown, 10, -1)
  duplicate = seed_message(db, engine, "Duplicate group", "g_2", "g_2")
  seed_copy(db, duplicate, 11, 0)
  folders = seed_message(db, engine, "Individual private folders", "u_11:u_12")
  seed_copy(db, folders, 10, sent_folder)
  seed_copy(db, folders, 11, received_folder, replied: 1, forwarded: 1)
  seed_copy(db, folders, 12, wrong_folder, deleted: 1, replied: 1, forwarded: 1)
  mismatch = seed_message(db, engine, "Wrong owner folder", "u_11")
  seed_copy(db, mismatch, 10, -1)
  seed_copy(db, mismatch, 11, wrong_folder)
  invalid = seed_message(db, engine, "Invalid label", "u_11")
  seed_copy(db, invalid, 11, invalid_folder, unread: 1)
  blank = seed_message(db, engine, "Blank Unicode label", "u_11")
  seed_copy(db, blank, 11, blank_folder, unread: 1)
  issues = []
  issue = ->(*args) { issues << args }
  read = db.snapshot { source_rows(db, engine, issue).to_h { |row| [row["id"], row] } }
  groups = [{ "id" => 2, "blind" => false }, { "id" => 3, "blind" => true }]
  check(read.fetch(mixed)["groups"] == groups && read.fetch(mixed)["recipients"] == [recipient(11), recipient(12, blind: true, read: true, via_group: true, replied: true, forwarded_message: true)], "Expanded group access or visible address incorrect")
  check(read.fetch(sent_only)["sent"] && read.fetch(sent_only)["recipients"].empty?, "Sent-only group message lost")
  check(!read.fetch(received_only)["sent"] && read.fetch(received_only)["recipients"] == [recipient(12, blind: true, read: true, via_group: true)], "One-sided group delivery lost")
  check(read.fetch(deleted_and_held)["recipients"].empty?, "Lost, withheld or unknown group copies were restored")
  check(read.fetch(self_delivered)["sent"] && read.fetch(self_delivered)["recipients"] == [recipient(10, blind: true, via_group: true)], "Distinguishable group sender receipt lost")
  check(!read.fetch(ambiguous)["sent"] && !read.fetch(ambiguous).key?("sent_labels") && read.fetch(ambiguous)["recipients"] == [recipient(12, blind: true, read: true, via_group: true)], "Ambiguous sender metadata or safe group copy changed")
  check(read.fetch(partial)["groups"] == groups.first(1) && read.fetch(partial)["recipients"] == [recipient(11, read: true)], "Unknown group granted an ambiguous delivery")
  check(!read.key?(unknown) && !read.key?(duplicate), "Unknown or duplicate group header persisted")
  individual = read.fetch(folders)
  check(individual["sent_labels"] == ["Sent & café"] && individual["recipients"] == [recipient(11, read: true, labels: ["Receipts <private>"], inbox: false, replied: true, forwarded_message: true), recipient(12, kept: false)], "Folder, status or deleted-copy privacy incorrect")
  check(read.fetch(mismatch)["recipients"] == [recipient(11, kept: false)], "Foreign private folder granted access")
  check(read.fetch(invalid)["recipients"] == [recipient(11)], "Invalid label altered retained access")
  check(read.fetch(blank)["recipients"] == [recipient(11)], "Blank Unicode label altered retained access")
  check(issues.any? { |kind, id, _| kind == "mail_folder" && id == invalid }, "Invalid folder label not reported")

  db.snapshot(write: true, commit: false) do
    adapter = BoardMove::PhpbbMail.new(db, engine)
    group_item = envelope(100, [recipient(11), recipient(12, blind: true, read: true, via_group: true)], groups: groups)
    check(adapter.write(group_item, subject: "Written groups", issue: issue), "Valid group mail write failed")
    msg, to, bcc, copies = written_row(db, "Written groups")
    check([to, bcc] == ["u_11:g_2", "g_3"] && copies == [[10, -1, 0, 0, 0, 0, 0], [11, 0, 1, 0, 0, 0, 0], [12, 0, 0, 0, 0, 0, 0]], "Group header exposed an expanded recipient or changed mailbox copies")
    check(adapter.write(envelope(101, [], groups: groups), subject: "Written sent only", issue: issue), "Sent-only group write failed")
    _, to, bcc, copies = written_row(db, "Written sent only")
    check([to, bcc] == ["g_2", "g_3"] && copies == [[10, -1, 0, 0, 0, 0, 0]], "Sent-only group acquired phantom recipients")
    before = db.query("SELECT COUNT(*) FROM {prefix}privmsgs").rows.dig(0, 0)
    check(!adapter.write(envelope(102, [recipient(12, blind: true, via_group: true)], groups: [{ "id" => 99, "blind" => false }]), subject: "Unknown target group", issue: issue), "Unknown destination group accepted")
    check(before == db.query("SELECT COUNT(*) FROM {prefix}privmsgs").rows.dig(0, 0), "Omitted group mail left a message")

    folder_item = envelope(103, [recipient(11, labels: ["Filed & <café>"], inbox: false, replied: true, forwarded_message: true), recipient(12, labels: ["Filed & <café>"], inbox: false)], sent_labels: ["My copies"])
    check(adapter.write(folder_item, subject: "Written folders", issue: issue), "Valid private folder write failed")
    folder_id, _, _, copies = written_row(db, "Written folders")
    check(copies.all? { |copy| copy[1].positive? } && copies.map { |copy| copy[1] }.uniq.size == 3, "Private folder ownership collapsed")
    check(copies[1].last(2) == [1, 1], "Native received status flags omitted")
    check(adapter.write(folder_item.merge("id" => 104), subject: "Written reused folders", issue: issue), "Exact private folder reuse failed")
    _, _, _, reused = written_row(db, "Written reused folders")
    check(reused == copies, "Same owner and label did not reuse native folder")
    counts = db.query("SELECT folder_id,user_id,folder_name,pm_count FROM {prefix}privmsgs_folder WHERE folder_id IN (#{copies.map { |row| row[1] }.join(',')}) ORDER BY user_id").rows
    check(counts.map { |_, owner, label, count| [owner, label, count] } == [[10, "My copies", 2], [11, "Filed &amp; &lt;café&gt;", 2], [12, "Filed &amp; &lt;café&gt;", 2]], "Native escaped labels or folder counts differ")
    returned = source_rows(db, engine, issue).to_h { |row| [row["id"], row] }
    check(returned.fetch(msg)["recipients"] == group_item["recipients"] && returned.fetch(msg)["groups"] == groups, "Group round trip altered delivery metadata")
    check(returned.fetch(folder_id)["sent_labels"] == folder_item["sent_labels"] && returned.fetch(folder_id)["recipients"] == folder_item["recipients"], "Folder and status round trip changed")

    unsupported = envelope(105, [recipient(11, labels: %w[One Two], inbox: false, forwarded: true), recipient(12, labels: ["Keep inbox"])], sent_labels: %w[Only One])
    check(adapter.write(unsupported, subject: "Unsupported labels", issue: issue), "Unrepresentable labels dropped valid mail")
    unsupported_id, _, _, copies = written_row(db, "Unsupported labels")
    check(copies == [[10, -1, 0, 0, 0, 0, 0], [11, 0, 1, 0, 0, 0, 0], [12, 0, 1, 0, 0, 0, 0]], "Unrepresentable placement or action forged native metadata")
    check(source_rows(db, engine, issue).find { |row| row["id"] == unsupported_id }["recipients"] == [recipient(11), recipient(12)], "Default placement emitted optional keys")
    check(issues.any? { |kind, id, _| kind == "mail_folder" && id == 105 }, "Unsupported labels not reported")
    check(issues.any? { |kind, id, _| kind == "mail_copy" && id == 105 }, "Recipient-forwarded action not reported")
    check(adapter.write(envelope(106, [], groups: groups, sent_labels: ["Ambiguous sender folder"]), subject: "Ambiguous sent folder", issue: issue), "Ambiguous group sent placement dropped mail")
    _, _, _, copies = written_row(db, "Ambiguous sent folder")
    check(copies.first[1] == -1, "Group sent placement became ambiguous")
  end

  # Deliberately change only this disposable synthetic table. Nontransactional
  # folder storage cannot participate in a private move rehearsal.
  db.query("ALTER TABLE {prefix}privmsgs_folder ENGINE=MyISAM")
  db = BoardTransfer::Database.new(connection, prefix)
  count = db.query("SELECT COUNT(*) FROM {prefix}privmsgs_folder").rows.dig(0, 0)
  db.snapshot(write: true, commit: false) do
    adapter = BoardMove::PhpbbMail.new(db, engine)
    check(adapter.write(envelope(107, [recipient(11, labels: ["Unsafe storage"], inbox: false)], sent_labels: ["Unsafe sent"]), subject: "Nontransactional folders", issue: issue), "Unavailable private folders dropped ordinary mail")
    _, _, _, copies = written_row(db, "Nontransactional folders")
    check(copies.map { |row| row[1] } == [-1, 0], "Nontransactional folder storage used")
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}privmsgs_folder").rows.dig(0, 0) == count, "Nontransactional folder writes escaped rollback")
  check(issues.any? { |kind, id, _| kind == "mail_folder" && id == 107 }, "Nontransactional folder omission not reported")
  puts "#{engine}: retained group-only and mixed group delivery, malformed/unknown headers, hidden recipient privacy, per-owner labels, status flags, exact counters and nontransactional folder fallback passed"
ensure
  connection.close
end
