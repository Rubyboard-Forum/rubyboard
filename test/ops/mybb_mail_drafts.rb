#!/usr/bin/env ruby
# Use a new disposable prefix, or set MYBB_ROOT to a fresh synthetic install
# with the same prefix to check the stock private.php draft editor as well.
require "open3"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/mybb_mail_drafts"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_draft_links"

abort "Use DISPOSABLE_TEST=yes and mybb18" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix = ENV.fetch("PREFIX")
abort "Use an isolated prefix" unless /\A[A-Za-z0-9_]{1,28}\z/.match?(prefix)
socket = ENV.fetch("DB_SOCKET")
abort "Use a local socket" unless socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)

def page(actor, query)
  script = File.expand_path("mybb_application_request.php", __dir__)
  html, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), script, actor, "private.php", query)
  raise "MyBB page failed" unless status.success? && !(html + err).match?(/Fatal error|Uncaught Error|internal SQL error/i)
  html
end

stamp = Time.now.to_i - 60
admin = ENV.fetch("MYBB_TEST_ADMIN", "SmokeAdmin")
if ENV["MYBB_ROOT"]
  abort "Use a fresh synthetic installation" unless db.query("SELECT username FROM {prefix}users").rows == [[admin]] &&
    db.query("SELECT 1 FROM {prefix}privatemessages LIMIT 1").rows.empty?
  page(admin, "folder=3")
  %w[users privatemessages].each { |table| db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB") }
  accounts = BoardMove::NativeAccounts.new(db, "mybb18", SecureRandom.hex(16))
  %w[DraftReader DraftHidden].each_with_index do |name, index|
    accounts.add("id" => index + 1, "name" => name, "time" => stamp)
    db.update("users", "uid", accounts.ids.fetch(index + 1), usergroup: 2, receivepms: 1)
  end
  owner = db.query("SELECT uid FROM {prefix}users WHERE usergroup=4").rows.fetch(0).first
  direct, blind = accounts.ids.values_at(1, 2)
else
  abort "Use an unused prefix" unless db.table_names.empty?
  db.query(<<~SQL)
    CREATE TABLE {prefix}privatemessages (
      pmid INT UNSIGNED AUTO_INCREMENT PRIMARY KEY, uid INT UNSIGNED NOT NULL, fromid INT UNSIGNED NOT NULL,
      toid INT UNSIGNED NOT NULL DEFAULT 0, recipients TEXT NOT NULL, folder SMALLINT UNSIGNED NOT NULL,
      subject VARCHAR(120) NOT NULL, message TEXT NOT NULL, dateline INT UNSIGNED NOT NULL,
      deletetime INT UNSIGNED NOT NULL DEFAULT 0, status TINYINT NOT NULL DEFAULT 0,
      includesig TINYINT NOT NULL DEFAULT 0, smilieoff TINYINT NOT NULL DEFAULT 0, receipt TINYINT NOT NULL DEFAULT 0
    ) ENGINE=InnoDB CHARACTER SET=utf8mb4
  SQL
  owner, direct, blind = 12, 31, 25
end

db.require_transactional!(%w[privatemessages])
adapter = BoardMove::MybbMailDrafts.new(db, "mybb18")
issues = []
issue = ->(kind, id, reason) { issues << [kind, id, reason] }
members = Set[owner, direct, blind]
read = lambda do
  rows = []
  adapter.read(members: members, issue: issue) { |row| rows << row }
  rows
end
draft = { "id" => 77, "member" => owner, "time" => stamp, "subject" => "Private camera notes",
  "body" => "[b]Draft test 𐌀[/b]\n& <film>", "to" => [direct], "bcc" => [blind] }
php = ->(attrs = {}) do
  db.insert("privatemessages", { uid: owner, fromid: owner, toid: 0, folder: 3, subject: draft["subject"],
    message: draft["body"], dateline: stamp, recipients: "a:0:{}" }.merge(attrs))
end

# A MyBB recipient's PM id differs from the sent copy id. Exercise both
# mappings and ensure a folder 3 row cannot become another live delivery.
db.snapshot(write: true) do
  mail = BoardMove::MybbMail.new(db, "mybb18")
  mail.separate_drafts!
  prior = { "id" => 90, "type" => "message", "sender" => direct, "time" => stamp, "body" => "Prior note",
    "sent" => true, "recipients" => [{ "member" => owner, "kept" => true, "blind" => false, "read" => true }] }
  identity = BoardMove::NativeAccounts.new(db, "mybb18", SecureRandom.hex(16))
  members.each { |uid| identity.ids[uid + 500] = uid }
  originals = identity.ids.invert
  reply = BoardMove::MailDraft.remap(draft) { |uid| originals.fetch(uid) }.merge("reply" => prior["id"], "reply_type" => "message")
  destination = BoardMove::NativeDraftLinks.new(db, "mybb18", issue: issue)
  destination.prepare(reply, Set.new)
  mail.write(prior, subject: "Previous", issue: issue) do |id, member|
    destination.delivered(prior, id, originals.fetch(member))
  end
  raise "Wrong draft owner" unless destination.write(reply, identity) == owner
  incoming = db.query("SELECT pmid FROM {prefix}privatemessages WHERE uid=#{owner} AND folder=1").rows.first.first
  raise "Reply bound to wrong mailbox" unless read.call.first["reply"] == incoming
  source = BoardMove::NativeDraftLinks.new(db, "mybb18", issue: issue)
  source.watch_replies(members)
  delivered = []
  mail.read(members: members, decode: ->(s) { s }, plain: ->(s, _) { s }, issue: issue) do |letter|
    source.observe(letter, "message", mail)
    delivered << letter.fetch("id")
  end
  buffer = []
  buffer.define_singleton_method(:add) { |kind, **row| self << [kind, row] }
  source.export(buffer, members)
  raise "Draft became a delivery" unless issues.empty? && delivered.size == 1
  raise "Draft reply lost on export" unless buffer.size == 1 && buffer.first.first == "mail_draft" &&
    buffer.first.last.except("id") == draft.merge("reply" => delivered.first, "reply_type" => "message").except("id")
end

db.snapshot(write: true) do
  prior = php.call(folder: 1, fromid: direct, toid: owner)
  foreign = php.call(folder: 1, fromid: owner, uid: direct)
  php.call(folder: 4)
  saved = draft.merge("reply" => prior)
  raise "Draft write failed" unless adapter.write(saved, issue: issue)
  raise "Wrong draft fields" unless read.call.first.except("id") == saved.except("id") && issues.empty?
  raise "Addressless draft lost" unless adapter.write(draft.merge("to" => [], "bcc" => []), issue: issue)
  raise "Blind draft lost" unless adapter.write(draft.merge("to" => []), issue: issue)
  raise "Foreign reply blocked draft" unless adapter.write(draft.merge("reply" => foreign), issue: issue)
  raise "Foreign reply not flagged" unless issues.size == 1
  issues.clear
  php.call(recipients: %(a:1:{s:3:"bcc";a:1:{i:0;s:#{blind.to_s.size}:"#{blind}";}}))
  php.call(recipients: BoardMove::MybbMail::AddressList.dump([direct, 999], [blind]), deletetime: foreign)
  rows = read.call
  raise "Lost addressless or blind draft" unless rows.size == 6 && rows[1].values_at("to", "bcc") == [[], []] &&
    [rows[2], rows[4]].all? { |r| r.values_at("to", "bcc") == [[], [blind]] }
  raise "Invalid reply escaped" if rows[3].key?("reply") || rows.last.key?("reply")
  raise "Missing address changed valid BCC" unless rows.last.except("id") == draft.except("id") && issues.size == 2
  bad = [
    { uid: direct }, { uid: 999, fromid: 999 }, { recipients: 'O:8:"stdClass":0:{}' },
    { recipients: 'a:1:{s:2:"to";a:1:{i:0;R:1;}}' }, { recipients: 'a:0:{}extra' },
    { recipients: BoardMove::MybbMail::AddressList.dump([direct], [direct]) },
    { recipients: BoardMove::MybbMail::AddressList.dump([direct], []), toid: blind }
  ]
  bad.each { |attrs| php.call(attrs) }
  issues.clear
  raise "Unsafe draft imported" unless read.call == rows && issues.size == bad.size + 2
  php.call(recipients: BoardMove::MybbMail::AddressList.dump([999], []))
  issues.clear
  last = read.call.last
  raise "Lost writing when last intended recipient left" unless last.values_at("to", "bcc", "body") == [[], [], draft["body"]] && issues.size == bad.size + 3
  [draft.merge("subject" => "x" * 86), draft.merge("body" => "x" * 65_536), draft.merge("body" => ""),
    draft.merge("to" => [2**32])].each do |row|
    raise "Unrepresentable draft written" if adapter.write(row, issue: issue)
  end
  raise "Private contents in warnings" unless issues.all? { |kind, id, reason|
    kind == "mail_draft" && id.is_a?(Integer) && !reason.match?(/camera notes|film|Draft test/)
  }
  103.times { php.call }
  raise "Batch boundary changed drafts" unless read.call.size == 110
end
raise "Rehearsal left private messages" unless db.query("SELECT pmid FROM {prefix}privatemessages").rows.empty?

issues.clear
db.snapshot(write: true, commit: true) { adapter.write(draft, issue: issue) }
native = db.query("SELECT pmid,uid,fromid,toid,folder,status,deletetime,receipt,includesig FROM {prefix}privatemessages").rows
raise "Delivery or tracking side effects" unless native.size == 1 && native.first.drop(1) == [owner, owner, 0, 3, 0, 0, 0, 0]
id = native.first.first
raise "Committed draft changed" unless read.call == [draft.merge("id" => id)] && issues.empty?
if ENV["MYBB_ROOT"]
  editor = page(admin, "action=send&pmid=#{id}")
  raise "Stock To or BCC misaddressed" unless editor.match?(/<textarea name="to"[^>]*>DraftReader,?\s*<\/textarea>/) &&
    editor.match?(/<textarea name="bcc"[^>]*>DraftHidden,?\s*<\/textarea>/)
  raise "Stock editor text changed" unless editor.include?(draft["subject"]) && editor.include?("[b]Draft test 𐌀[/b]") &&
    editor.include?("&amp; &lt;film&gt;")
  %w[DraftReader DraftHidden].each do |name|
    raise "Draft exposed to addressee" if page(name, "action=read&pmid=#{id}").include?(draft["subject"])
  end
  raise "Draft opened a delivery" unless db.query("SELECT pmid FROM {prefix}privatemessages").rows == [[id]]
else
  # A stripped legacy schema has the editable fields but no reply link.
  # Use only the table this fixture created under its unused prefix.
  db.query("ALTER TABLE {prefix}privatemessages RENAME COLUMN deletetime TO unused_legacy_field")
  adapter = BoardMove::MybbMailDrafts.new(db, "mybb18")
  raise "Minimal schema changed existing draft" unless read.call == [draft.merge("id" => id)] && issues.empty?
  db.snapshot(write: true) do
    raise "Minimal schema dropped draft" unless adapter.write(draft.merge("reply" => 55), issue: issue)
    raise "Missing reply field not flagged" unless issues.size == 1 && issues.first.last.include?("reply")
    raise "Minimal schema guessed a reply" unless read.call.last.except("id") == draft.except("id")
  end
end
puts "MyBB draft storage, rollback, binding, addressing and editing passed#{' with stock private.php' if ENV['MYBB_ROOT']}."
