#!/usr/bin/env ruby
# Use a synthetic forum_move fixture containing Author, Host, Reader, Peer.
# Clone the native table shapes to a fresh prefix; all new data rolls back.
# DISPOSABLE_TEST=yes PREFIX=rb_folder_smf_ PROFILE_TEMPLATE_PREFIX=qa190smf_ \
#   ruby test/ops/smf_mail_folders.rb smf21
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/smf_mail"
require_relative "../../lib/board_move/smf_mail_labels"

abort "Choose a disposable synthetic SMF fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.size == 1 && %w[smf20 smf21].include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "PROFILE_TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Choose an unused scratch prefix" unless db.table_names.empty?

def check(value, error)
  raise error unless value
end

legacy = engine == "smf20"
created = []
begin
  tables = %w[members personal_messages pm_recipients] + (legacy ? [] : %w[pm_labels pm_labeled_messages])
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  # Reduced migration templates may not include the optional stock rules
  # table. Use its native action-storage shape, with only synthetic rules.
  db.query(<<~SQL)
    CREATE TABLE {prefix}pm_rules (
      id_rule INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,id_member INT UNSIGNED NOT NULL,
      rule_name VARCHAR(60) NOT NULL,criteria TEXT NOT NULL,actions TEXT NOT NULL,
      delete_pm TINYINT UNSIGNED NOT NULL DEFAULT 0,is_or TINYINT UNSIGNED NOT NULL DEFAULT 0,
      KEY id_member(id_member)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
  SQL
  created << "pm_rules"
  db.query("INSERT INTO {prefix}members SELECT * FROM #{template}members WHERE member_name IN ('Author','Host','Reader','Peer')")
  db = BoardTransfer::Database.new(connection, prefix)
  ids = db.query("SELECT member_name,id_member FROM {prefix}members").rows.to_h
  sender, bob, clare, dave = %w[Author Host Reader Peer].map { |name| ids.fetch(name) }
  labels = BoardMove::SmfMailLabels.new(db, engine)
  mail = BoardMove::SmfMail.new(db, engine)
  source = BoardTransfer::Source.new(db, engine)
  issues = []
  report = ->(*args) { issues << args }
  db.snapshot(write: true, commit: false) do
    native = ["Empty &amp; private", "Filed", "Case", "case", "Inbox", "Stock's apostrophe", "Duplicate &amp; label"] +
      (1..260).map { |number| "Folder #{number}" } + ["Duplicate &#38; label", "<b>Unsafe</b>", "&#0;"]
    if legacy
      db.query("UPDATE {prefix}members SET message_labels='' WHERE id_member IN (#{ids.values.join(',')})")
      db.update("members", "id_member", bob, message_labels: native.join(","))
      db.update("members", "id_member", sender, message_labels: "<b>Excluded owner</b>")
    else
      native.each { |name| db.insert("pm_labels", id_member: bob, name: name) }
      db.insert("pm_labels", id_member: sender, name: "<b>Excluded owner</b>")
    end
    rows = labels.each_folder(members: Set[bob], issue: report).to_a
    expected = ["Empty & private", "Filed", "Case", "case", "Inbox", "Stock's apostrophe"] + (1..260).map { |number| "Folder #{number}" }
    check(rows == expected.map { |name| [bob, name] }, "Folder enumeration omitted valid definitions, merged case variants or exported ambiguous names")
    check(issues.any? && issues.all? { |kind, member, _| kind == "mail_folder" && member == bob }, "Subset read reported other owners or omitted ambiguity review")
    check(!labels.install_folder(member: bob, name: "Duplicate & label", issue: report), "Ambiguous duplicate label reused")
    check(!labels.install_folder(member: bob, name: "Fresh", issue: report), "Malformed native definitions allowed ambiguous creation")

    names = ["Café & books", "Books, notes", "Own 'quote'", "Inbox", "Case", "case"]
    names.each { |name| check(labels.install_folder(member: clare, name: name, issue: report), "Valid empty label installation failed") }
    check(labels.each_folder(members: Set[clare], issue: report).to_a == names.map { |name| [clare, name] }, "New empty labels did not return exactly")
    names.each { |name| check(labels.install_folder(member: clare, name: name, issue: report), "Exact existing label was not idempotent") }
    if legacy
      wide = "&" * 7
      check(labels.install_folder(member: clare, name: wide, issue: report), "Legacy editor's entity-aware length was truncated")
      names << wide
    end
    invalid = ["", " leading", "\\n" * 2 + "\n", "L" * 31]
    invalid << "&" * 7 unless legacy
    invalid.each do |name|
      check(!labels.install_folder(member: clare, name: name, issue: report), "Bad or oversized label was created")
    end
    check(!labels.install_folder(member: 7_000_000, name: "Missing owner", issue: report), "Nonexistent native owner accepted")
    check(labels.each_folder(members: Set[clare], issue: report).to_a == names.map { |name| [clare, name] }, "Refused labels changed native mailbox definitions")

    delivery = { "member" => clare, "blind" => false, "kept" => true, "read" => true, "labels" => [names.first], "inbox" => false }
    message = { "id" => 117, "sender" => sender, "sent" => true, "time" => Time.now.to_i - 60, "body" => "Synthetic private letter", "recipients" => [delivery] }
    check(mail.write(message, subject: "Synthetic letter", issue: report), "Ordinary labeled message write failed")
    pm = db.query("SELECT id_pm FROM {prefix}personal_messages WHERE id_member_from=#{sender}").rows.dig(0, 0)
    messages = -> { db.query("SELECT * FROM {prefix}personal_messages ORDER BY id_pm").rows }
    recipients = -> { db.query("SELECT * FROM {prefix}pm_recipients ORDER BY id_pm,id_member").rows }
    links = -> { legacy ? [] : db.query("SELECT * FROM {prefix}pm_labeled_messages ORDER BY id_label,id_pm").rows }
    before = [messages.call, recipients.call, links.call]
    check(labels.install_folder(member: clare, name: names.first, issue: report), "Already-filed native label was not recognized")
    check(labels.install_folder(member: clare, name: "Empty after mail", issue: report), "Empty definition after mail was refused")
    check([messages.call, recipients.call, links.call] == before, "Empty label installation altered retained copies or their links")
    restored = []
    mail.read(members: ids.values, decode: source.method(:decode), plain: source.method(:plain_text), issue: report) { |row| restored << row }
    check(restored.one? && restored.first["recipients"] == [delivery], "Ordinary message or filed label changed")
    check(labels.install_folder(member: sender, name: names.first, issue: report) == false, "Unsafe existing sender definitions accepted creation")

    # A previously deleted positional/global label can leave references.
    # Creating an empty folder must not make those references valid again.
    if legacy
      db.insert("pm_recipients", id_pm: pm, id_member: dave, bcc: 1, deleted: 1, is_read: 0, is_new: 0, labels: "0")
      existing = recipients.call
      check(!labels.install_folder(member: dave, name: "Orphan guard", issue: report), "Stale positional label ID was reused")
      check(recipients.call == existing && labels.each_folder(members: Set[dave], issue: report).to_a.empty?, "Stale positional copy changed")
      db.query("DELETE FROM {prefix}pm_recipients WHERE id_pm=#{pm} AND id_member=#{dave}")
      action = 'a:1:{i:0;a:2:{s:1:"t";s:3:"lab";s:1:"v";i:0;}}'
    else
      candidate = db.query("SELECT auto_increment FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name='{prefix}pm_labels'").rows.dig(0, 0)
      db.insert("pm_labeled_messages", id_pm: pm, id_label: candidate)
      existing = links.call
      check(!labels.install_folder(member: dave, name: "Orphan guard", issue: report), "Orphan global label ID was reused")
      check(links.call == existing && db.query("SELECT id_label FROM {prefix}pm_labels WHERE id_label=#{candidate}").rows.empty?, "Orphan global link was activated or modified")
      candidate = db.query("SELECT auto_increment FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name='{prefix}pm_labels'").rows.dig(0, 0)
      action = JSON.generate([{ "t" => "lab", "v" => candidate }])
    end
    rule = db.insert("pm_rules", id_member: dave, rule_name: "Synthetic old rule", criteria: "", actions: action)
    check(!labels.install_folder(member: dave, name: "Rule guard", issue: report), "Orphan rule reference was activated")
    check(labels.each_folder(members: Set[dave], issue: report).to_a.empty?, "Refused orphan rule left a folder")
    db.update("pm_rules", "id_rule", rule, actions: "malformed")
    check(!labels.install_folder(member: dave, name: "Malformed rule guard", issue: report), "Unverifiable rule allowed new label")
    db.update("pm_rules", "id_rule", rule, actions: legacy ? 'a:0:{}' : '[]')
    check(labels.install_folder(member: dave, name: "Independent empty folder", issue: report), "Unreferenced safe label was refused")
    check(labels.each_folder(members: Set[dave], issue: report).to_a == [[dave, "Independent empty folder"]], "Independent mailbox folder missing")

    unless legacy
      owner = 7_000_000
      db.insert("pm_labels", id_member: owner, name: "Orphan owner")
      owner_issues = []
      check(labels.each_folder(members: Set[owner], issue: ->(*args) { owner_issues << args }).to_a.empty? &&
        owner_issues.one? && owner_issues.first[1] == owner, "Orphan modern label owner unreported")
    end
    check(issues.any? { |_, _, reason| reason.include?("reference mail or rules") }, "Orphan label warning missing")
    check(issues.none? { |_, _, reason| reason.match?(/Duplicate & label|Excluded owner|Own 'quote'|Orphan guard/) }, "Warning exposed a private label name")
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}personal_messages").rows == [[0]], "Rollback left private messages")
  check(db.query("SELECT COUNT(*) FROM {prefix}pm_rules").rows == [[0]], "Rollback left private rules")
  puts "#{engine}: paged empty/populated labels, exact owner names, duplicate and unsafe omission, replay, orphan ID/rule guards, ordinary mail isolation and rollback passed"
ensure
  db.query("DROP TABLE #{created.map { |table| "{prefix}#{table}" }.join(',')}") if created.any?
  connection.close
end
