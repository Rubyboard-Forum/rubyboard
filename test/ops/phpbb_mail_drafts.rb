#!/usr/bin/env ruby
# Direct synthetic stock-draft schemas; no native message delivery.
# DISPOSABLE_TEST=yes PREFIX=draft_test_ ruby test/ops/phpbb_mail_drafts.rb phpbb33
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_mail_drafts"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB draft prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,32}\z/.match?(prefix)
socket = ENV.fetch("DB_SOCKET")
abort "Use a local socket" unless socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]

def check(value, message)
  raise message unless value
end

def seed(db, owner, subject, body, topic: 0, forum: 0, time: 1550000000)
  db.insert("drafts", user_id: owner, topic_id: topic, forum_id: forum, save_time: time, draft_subject: subject, draft_message: body)
end

def item(id, member: 10, subject: "Draft café & \"quote\" 😀", body: "[b]Raw editor text[/b]\n<script>literal</script> &amp; 😀", **extra)
  { "id" => id, "member" => member, "time" => 1550000001, "subject" => subject, "body" => body, "to" => [], "bcc" => [] }.merge(extra.transform_keys(&:to_s))
end

def rows(db, engine, issue)
  BoardMove::PhpbbMailDrafts.new(db, engine).read(members: Set[1, 10, 11], issue: issue).to_a
end

# Simulate an unexpected native rewrite or unusable insert ID. Test the
# real stored rows, including changes an insensitive collation would hide.
def check_write_guard(db, engine, field, replacement)
  altered = db.dup
  altered.define_singleton_method(:insert) do |table, fields|
    id = super(table, fields)
    if field == :draft_id
      replacement
    else
      update(table, "draft_id", id, field => replacement)
      id
    end
  end
  before = db.query("SELECT COUNT(*) FROM {prefix}drafts").rows
  begin
    altered.snapshot(write: true, commit: true) do
      BoardMove::PhpbbMailDrafts.new(altered, engine).write(item(115, subject: "Café", body: "A & B"), issue: ->(*) {})
    end
    raise "Accepted altered draft #{field}"
  rescue BoardTransfer::Invalid => error
    check(!error.message.include?("Café"), "Draft text exposed by a failed verification")
    check(db.query("SELECT COUNT(*) FROM {prefix}drafts").rows == before, "Failed verification left a private draft")
  end
end

created = []
begin
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Draft test prefix already exists")
  db.query(<<~SQL)
    CREATE TABLE {prefix}drafts (
      draft_id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY, user_id INT UNSIGNED NOT NULL,
      topic_id INT UNSIGNED DEFAULT 0, forum_id INT UNSIGNED DEFAULT 0, save_time BIGINT NOT NULL,
      draft_subject VARCHAR(255) NOT NULL, draft_message MEDIUMTEXT NOT NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3
  SQL
  created << "drafts"
  db.query("CREATE TABLE {prefix}users (user_id INT UNSIGNED PRIMARY KEY, user_type TINYINT NOT NULL, user_unread_privmsg INT DEFAULT 0, user_new_privmsg INT DEFAULT 0)")
  created << "users"
  db.query("CREATE TABLE {prefix}privmsgs (msg_id INT UNSIGNED PRIMARY KEY)")
  created << "privmsgs"
  db.query("CREATE TABLE {prefix}privmsgs_to (msg_id INT UNSIGNED,user_id INT UNSIGNED)")
  created << "privmsgs_to"
  db.query("CREATE TABLE {prefix}notifications (notification_id INT UNSIGNED PRIMARY KEY)")
  created << "notifications"
  db = BoardTransfer::Database.new(connection, prefix)
  db.insert("users", user_id: 1, user_type: 2)
  db.insert("users", user_id: 10, user_type: 1, user_unread_privmsg: 3)
  db.insert("users", user_id: 11, user_type: 0)
  db.insert("users", user_id: 12, user_type: 2)
  db.insert("privmsgs", msg_id: 5)
  db.insert("privmsgs_to", msg_id: 5, user_id: 10)
  db.insert("notifications", notification_id: 9)
  modern = %w[phpbb32 phpbb33].include?(engine)
  # This is the stock s9e Unparser's representation of editable BBCode:
  # text inside s/e delimiters survives; br has a real newline beside it.
  legacy = "[b]café[/b]\n&lt;tag&gt; &amp;amp; &#128512;"
  rich = '<r><B><s>[b]</s>café<e>[/b]</e></B><br/>' + "\n" + '&lt;tag&gt; &amp;amp; &#128512;</r>'
  first = seed(db, 10, "Subject &amp; café &#128512;", modern ? rich : legacy)
  upgraded = seed(db, 11, "Legacy subject", "escape &lt;literal&gt;\nline two &amp;#128512;")
  incomplete_subject = seed(db, 10, "", modern ? "<t>Body only</t>" : "Body only")
  incomplete_body = seed(db, 10, "Subject only", modern ? "<t></t>" : "")
  public1 = seed(db, 10, "Ordinary forum draft", "Private adapter must not read", forum: 4)
  public2 = seed(db, 10, "Global topic draft", "Private adapter must not read", topic: 8)
  owner = seed(db, 99, "Unavailable owner", "Omit")
  guest = seed(db, 1, "Anonymous draft", "Omit")
  empty = seed(db, 10, "", "")
  invalid = seed(db, 10, "NUL", "Encoded &#0; NUL")
  overlong = seed(db, 10, "Long body", "x" * 500_001)
  invalid_date = seed(db, 10, "Wrong date", "Omit", time: -1)
  malformed = seed(db, 10, "Malformed content", modern ? "<r><B>missing close</r>" : "<script>raw native markup</script>")
  dtd = seed(db, 10, "Unknown native markup", modern ? "<r><!DOCTYPE fake><B>content</B></r>" : "<not-escaped>")
  if modern
    nested = seed(db, 10, "Markup stored as text", '<r xmlns:x="urn:synthetic"><URL url="https://example.invalid/?q=&gt;"><s>[url=https://example.invalid]</s>literal<e>[/url]</e></URL><br/>' + "\n" + '&lt;script&gt;literal&lt;/script&gt;</r>')
  end

  issues = []
  issue = ->(*args) { issues << args }
  before = db.query("SELECT draft_id,user_id,save_time,draft_subject FROM {prefix}drafts ORDER BY draft_id").rows
  read = db.snapshot { rows(db, engine, issue).to_h { |row| [row["id"], row] } }
  check(before == db.query("SELECT draft_id,user_id,save_time,draft_subject FROM {prefix}drafts ORDER BY draft_id").rows, "Native source drafts changed")
  check(read.fetch(first).slice("subject", "body", "member", "to", "bcc") == {
    "subject" => "Subject & café 😀", "body" => "[b]café[/b]\n<tag> &amp; 😀", "member" => 10, "to" => [], "bcc" => [] }, "Editable native draft text or owner changed")
  check(read.fetch(upgraded)["body"] == "escape <literal>\nline two &#128512;", "Legacy escaped literal changed")
  check(read.fetch(incomplete_subject)["subject"] == "" && read.fetch(incomplete_body)["body"] == "", "Incomplete writing was lost")
  check(!read.key?(public1) && !read.key?(public2), "Forum or global-topic draft entered private draft extraction")
  [owner, guest, empty, invalid, overlong, invalid_date, malformed, dtd].each do |id|
    check(!read.key?(id) && issues.any? { |kind, issue_id, _| kind == "mail_draft" && issue_id == id }, "Invalid draft escaped or omission unreported")
  end
  if modern
    check(read.fetch(nested)["body"] == "[url=https://example.invalid]literal[/url]\n<script>literal</script>", "Rich original editor delimiters or literal tag lost")
  end
  read.each_value do |row|
    BoardMove::MailDraft.validate!(row)
    check(issues.none? { |_, id, _| id == row["id"] }, "Ordinary phpBB draft raised a spurious omission")
  end

  db.snapshot(write: true, commit: false) do
    adapter = BoardMove::PhpbbMailDrafts.new(db, engine)
    original = item(100, to: [11], bcc: [12], reply: 5, reply_type: "message")
    written = adapter.write(original, issue: issue)
    id, user, forum, topic, subject, body, saved = db.query("SELECT draft_id,user_id,forum_id,topic_id,draft_subject,draft_message,save_time FROM {prefix}drafts ORDER BY draft_id DESC LIMIT 1").rows.first
    check(written == id && BoardMove::MailDraft.id?(written), "Missing exact new phpBB draft ID")
    check([user, forum, topic, saved] == [10, 0, 0, original["time"]], "Destination draft scope/date changed")
    check(subject.include?("&#128512;") && body.include?("&#128512;") && !body.include?("<script>literal</script>"), "Destination escaped Unicode/editor text unsafe")
    check(body.start_with?("<t>") == modern, "Wrong destination native draft format")
    actual = rows(db, engine, issue).find { |row| row["id"] == id }
    check(actual == original.slice("member", "time", "subject", "body").merge("id" => id, "to" => [], "bcc" => []), "Native draft did not round-trip exact editable text")
    check(issues.any? { |kind, id, reason| kind == "mail_draft" && id == 100 && reason.include?("cannot retain") }, "Missing native address/reply omission")
    plain = item(101, subject: "Only title", body: "")
    ids = 2.times.map { adapter.write(plain, issue: issue) }
    check(ids.uniq.length == 2 && ids == db.query("SELECT draft_id FROM {prefix}drafts WHERE draft_id>#{id} ORDER BY draft_id").rows.flatten,
      "Identical drafts did not get independent native IDs")
    check(issues.none? { |_, source, _| source == 101 }, "Unaddressed draft write reported invented losses")
    [{ to: [11] }, { bcc: [11] }, { reply: 5, reply_type: "message" }].each_with_index do |fields, index|
      source = 200 + index
      adapter.write(item(source, **fields), issue: issue)
      notices = issues.select { |kind, original_id, _| kind == "mail_draft" && original_id == source }
      check(notices.one? && notices.first.last.include?("cannot retain"), "Missing write omission for address or reply")
    end
    count = db.query("SELECT COUNT(*) FROM {prefix}drafts").rows.dig(0, 0)
    invalid_writes = [item(102, member: 1), item(103, member: 12), item(104, member: 99), item(105, subject: "x" * 256),
      item(106, subject: "<" * 100), item(107, body: "x" * 500_001), item(108, to: [11], bcc: [11]), item(109, body: "\0"),
      item(113, body: "\xff".b)]
    invalid_writes << item(110, body: "XML\u0001control") if modern
    invalid_writes.each do |row|
      check(!adapter.write(row, issue: issue), "Unsafe or unrepresentable draft accepted")
    end
    check(db.query("SELECT COUNT(*) FROM {prefix}drafts").rows.dig(0, 0) == count, "Omitted draft created destination rows")
    check(db.query("SELECT msg_id FROM {prefix}privmsgs").rows == [[5]] && db.query("SELECT msg_id,user_id FROM {prefix}privmsgs_to").rows == [[5, 10]] &&
      db.query("SELECT notification_id FROM {prefix}notifications").rows == [[9]] && db.query("SELECT user_unread_privmsg,user_new_privmsg FROM {prefix}users WHERE user_id=10").rows == [[3, 0]], "Private draft created delivery state or notifications")
  end

  { draft_id: 0, user_id: 11, forum_id: 1, topic_id: 2, save_time: 1550000000,
    draft_subject: "café ", draft_message: modern ? "<t>A &#38; B</t>" : "A &#38; B" }.each do |field, replacement|
    check_write_guard(db, engine, field, replacement)
  end

  # Only this disposable synthetic table is deliberately converted so the
  # adapter's transactional requirement can be verified without risking data.
  db.query("ALTER TABLE {prefix}drafts ENGINE=MyISAM")
  db = BoardTransfer::Database.new(connection, prefix)
  count = db.query("SELECT COUNT(*) FROM {prefix}drafts").rows.dig(0, 0)
  db.snapshot(write: true, commit: false) do
    check(!BoardMove::PhpbbMailDrafts.new(db, engine).write(item(111), issue: issue), "Nontransactional native draft write accepted")
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}drafts").rows.dig(0, 0) == count, "Nontransactional draft write escaped rollback")

  sparse_prefix = "#{prefix}sparse_"
  sparse = BoardTransfer::Database.new(connection, sparse_prefix)
  check(sparse.table_names.empty?, "Sparse prefix already exists")
  check(rows(sparse, engine, issue).empty?, "Missing native draft table failed")
  sparse.query("CREATE TABLE {prefix}drafts (draft_id INT PRIMARY KEY,user_id INT)")
  created << "sparse_drafts"
  sparse = BoardTransfer::Database.new(connection, sparse_prefix)
  check(rows(sparse, engine, issue).empty?, "Incomplete draft schema emitted rows")
  check(!BoardMove::PhpbbMailDrafts.new(sparse, engine).write(item(112), issue: issue), "Incomplete native draft schema accepted a write")
  puts "#{engine}: owner-only drafts, exact insert IDs and stored bytes, address/reply notices, bounds, sparse/nontransactional schema and rollback passed"
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
