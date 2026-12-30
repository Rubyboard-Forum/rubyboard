#!/usr/bin/env ruby
# Use only a disposable native SMF 2.0/2.1 installer database. All full-schema
# fixture data is rolled back; the isolated limited-schema tables are removed.
require "json"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/smf_history"
require_relative "../../lib/board_move/history_record"

abort "Set DISPOSABLE_TEST=yes for a test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Use smf20 or smf21" unless %w[smf20 smf21].include?(engine)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"),
  username: ENV.fetch("DB_USER"), password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX", "smf_"))
db.require_transactional!(%w[log_actions log_comments log_reported log_reported_comments log_member_notices messages topics boards categories settings])

# Matches the stock native serialize(array(...)) byte representation. This
# only makes test strings; the adapter never invokes native PHP deserialization.
def php(value)
  case value
  when Hash then "a:#{value.size}:{#{value.map { |key, entry| php(key) + php(entry) }.join}}"
  when String then "s:#{value.bytesize}:\"#{value}\";"
  when Integer then "i:#{value};"
  when true, false then "b:#{value ? 1 : 0};"
  end
end

def history(db, engine)
  rows, issues = [], []
  BoardMove::SmfHistory.new(db, engine).read(issue: ->(*issue) { issues << issue }) { |row| rows << row }
  [rows, issues]
end

begin
  db.snapshot(write: true, commit: false) do
    now = Time.now.to_i - 100
    encode = engine == "smf20" ? method(:php) : JSON.method(:generate)
    actor, subject, reporter = 101, 102, 103
    category_fields = engine == "smf21" ? { description: "" } : {}
    category = db.insert("categories", name: "Historical fixtures", **category_fields)
    board = db.insert("boards", id_cat: category, name: "Original board", description: "", member_groups: "")
    recycle = db.insert("boards", id_cat: category, name: "Recycle archive", description: "", member_groups: "")
    %w[recycle_enable recycle_board].zip(["1", recycle.to_s]).each do |key, value|
      db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('#{key}','#{value}') ON DUPLICATE KEY UPDATE value=VALUES(value)")
    end
    topic = db.insert("topics", id_board: board, approved: 1)
    visible = db.insert("messages", id_topic: topic, id_board: board, id_member: subject,
      poster_time: now, subject: "Original subject", poster_name: "Subject", body: "Current post body", approved: 1)
    waiting = db.insert("messages", id_topic: topic, id_board: board, id_member: reporter,
      poster_time: now, subject: "Waiting reply", poster_name: "Reporter", body: "Pending café &amp; text", approved: 0)
    db.update("topics", "id_topic", topic, id_first_msg: visible, id_last_msg: waiting)
    pending_topic = db.insert("topics", id_board: board, approved: 0)
    first_pending = db.insert("messages", id_topic: pending_topic, id_board: board, id_member: subject,
      poster_time: now, subject: "Waiting topic", body: "Awaiting topic approval", approved: 0)
    pending_reply = db.insert("messages", id_topic: pending_topic, id_board: board, id_member: reporter,
      poster_time: now, subject: "Reply", body: "Reply inside waiting topic", approved: 1)
    db.update("topics", "id_topic", pending_topic, id_first_msg: first_pending, id_last_msg: pending_reply)
    orphan = db.insert("messages", id_topic: 9_000_000, id_board: board, poster_time: now, subject: "Orphan", body: "Orphan body", approved: 0)
    moved_topic = db.insert("topics", id_board: board, approved: 0)
    moved = db.insert("messages", id_topic: moved_topic, id_board: board, poster_time: now,
      subject: "Moved placeholder", body: "Placeholder text", icon: "moved", approved: 0)
    db.update("topics", "id_topic", moved_topic, id_first_msg: moved, id_last_msg: moved)
    removed_topic = db.insert("topics", id_board: recycle, id_previous_board: board, approved: 1)
    removed = db.insert("messages", id_topic: removed_topic, id_board: recycle, id_member: subject,
      poster_time: now, subject: "Deleted topic", body: "Retained deleted topic text")
    db.update("topics", "id_topic", removed_topic, id_first_msg: removed, id_last_msg: removed)
    recycled_topic = db.insert("topics", id_board: recycle, id_previous_topic: topic, approved: 1)
    recycled_post = db.insert("messages", id_topic: recycled_topic, id_board: recycle, id_member: subject,
      poster_time: now, subject: "Deleted reply", body: "Retained deleted reply text", icon: "recycled")
    db.update("topics", "id_topic", recycled_topic, id_first_msg: recycled_post, id_last_msg: recycled_post)
    unknown_topic = db.insert("topics", id_board: recycle, approved: 1)
    hidden_only = db.insert("messages", id_topic: unknown_topic, id_board: recycle, poster_time: now,
      subject: "Ordinary hidden", body: "No deletion marker")
    db.update("topics", "id_topic", unknown_topic, id_first_msg: hidden_only, id_last_msg: hidden_only)

    report_body = "A report-time snapshot\nCafé &amp; <old> body"
    report_id = db.insert("log_reported", id_msg: visible, id_topic: topic, id_board: board, id_member: subject,
      membername: "Historical author", subject: "Reported original", body: report_body, time_started: now, time_updated: now + 5,
      num_reports: 1, closed: 1, ignore_all: 0)
    legacy_report = engine == "smf20" ? { email_address: "dedicated-email@example.invalid", member_ip: "192.0.2.90" } : {}
    reporter_id = db.insert("log_reported_comments", id_report: report_id, id_member: reporter, membername: "Reporter",
      comment: "Report reason &amp; café", time_sent: now + 1, **legacy_report)
    orphan_note = db.insert("log_reported_comments", id_report: 7_000_000, id_member: reporter, membername: "Reporter",
      comment: "Report no longer present", time_sent: now + 2, **legacy_report)
    note_id = db.insert("log_comments", id_member: actor, member_name: "Staff", comment_type: "reportc", id_notice: report_id,
      log_time: now + 3, body: "Independent staff follow-up")
    standalone_id = db.insert("log_comments", id_member: actor, member_name: "Staff", comment_type: "modnote",
      log_time: now + 4, body: "Staff dashboard note")
    notice = db.insert("log_member_notices", subject: "Excluded notification subject", body: "EXCLUDED PRIVATE NOTIFICATION")
    warning_id = db.insert("log_comments", id_member: actor, member_name: "Staff", comment_type: "warning", id_recipient: subject,
      recipient_name: "Historical author", log_time: now + 5, id_notice: notice, counter: -10, body: "Warning reason café &amp; evidence")
    db.insert("log_comments", id_member: actor, member_name: "Staff", comment_type: "warntpl", log_time: now,
      body: "EXCLUDED REUSABLE TEMPLATE")
    member_report = if engine == "smf21"
      db.insert("log_reported", id_member: subject, membername: "Historical author", subject: "", body: "", time_started: now,
        time_updated: now, num_reports: 1, closed: 0)
    end
    oversized = if engine == "smf21"
      db.insert("log_reported", id_msg: visible, id_topic: topic, id_board: board, id_member: subject,
        subject: "Overlarge snapshot", body: "x" * (512 * 1024 + 1), time_started: now)
    end
    escaped = if engine == "smf21"
      db.insert("log_reported", id_msg: visible, id_topic: topic, id_board: board, id_member: subject,
        subject: "JSON size boundary", body: '"' * (300 * 1024), time_started: now)
    end

    action_data = { "member" => subject, "reason" => "Moderated café &amp; reason", "subject" => "Original subject",
      "board_from" => board, "board_to" => recycle, "report" => report_id, "ip" => "192.0.2.99", "password" => "EXCLUDED SECRET EXTRA",
      "unknown" => { "token" => "EXCLUDED NESTED TOKEN" } }
    action_id = db.insert("log_actions", id_log: 1, log_time: now, id_member: actor, action: "modify", id_board: board,
      id_topic: topic, id_msg: visible, extra: encode.call(action_data))
    bad = engine == "smf20" ? 'a:1:{s:6:"reason";O:8:"EvilTest":0:{}}' : '{ malformed JSON'
    malformed_id = db.insert("log_actions", id_log: 1, log_time: now, id_member: actor, action: "lock", extra: bad)
    ban_id = db.insert("log_actions", id_log: 1, log_time: now, id_member: actor, action: "ban", extra: encode.call({
      "member" => subject, "type" => "ip_range", "ip_range" => "192.0.2.97", "new" => true }))
    unknown_id = db.insert("log_actions", id_log: 1, log_time: now, id_member: actor, action: "custom_action", extra: encode.call({ "reason" => "EXCLUDED UNKNOWN EXTRA" }))
    excluded = [2, 3].map do |type|
      db.insert("log_actions", id_log: type, log_time: now, id_member: actor, action: "profile", extra: encode.call({ "reason" => "EXCLUDED USER OR ADMIN LOG" }))
    end
    excluded << db.insert("log_actions", id_log: 1, log_time: now, id_member: actor, action: "delete_pm", extra: encode.call({ "reason" => "EXCLUDED PRIVATE MAIL ACTION" }))
    batch = 51.times.map { db.insert("log_actions", id_log: 1, log_time: now, id_member: actor, action: "lock", id_topic: topic, extra: encode.call({})) }

    rows, issues = history(db, engine)
    find = ->(table, id) { rows.find { |row| row["table"] == table && row["id"] == id } or raise "Missing history #{table} #{id}" }
    mod = find.call("log_actions", action_id)
    raise "Moderation refs or exact reason changed" unless mod.values_at("kind", "actor", "member", "forum", "topic", "post") == ["moderation", actor, subject, board, topic, visible] &&
      mod["data"].values_at("reason", "subject", "board_from", "board_to", "report") == action_data.values_at("reason", "subject", "board_from", "board_to", "report")
    raise "Moderation action batch lost records" unless batch.all? { |id| find.call("log_actions", id) }
    raise "Malformed extras revived" if find.call("log_actions", malformed_id)["data"].key?("extra")
    raise "Ban details were exposed" unless find.call("log_actions", ban_id)["data"].slice("member", "type", "new") == { "member" => subject, "type" => "ip_range", "new" => true }
    raise "Unknown extra exposed" if find.call("log_actions", unknown_id)["data"].key?("reason")
    raise "Out of scope logs returned" if rows.any? { |row| row["table"] == "log_actions" && excluded.include?(row["id"]) }
    report = find.call("log_reported", report_id)
    raise "Report-time snapshot or status changed" unless report.values_at("kind", "member", "forum", "topic", "post") == ["report", subject, board, topic, visible] &&
      report["data"].values_at("subject", "body", "closed", "time_updated") == ["Reported original", report_body, 1, now + 5]
    raise "Member report lost" if member_report && find.call("log_reported", member_report)["post"]
    [oversized, escaped].compact.each do |id|
      raise "Oversized body not omitted" if find.call("log_reported", id)["data"]["body"]
      raise "Oversized body issue missing" unless issues.any? { |_, original, reason| original == id && reason.include?("oversized") }
    end
    reporter_row = find.call("log_reported_comments", reporter_id)
    raise "Reporter note links lost" unless reporter_row.values_at("kind", "actor", "member", "forum", "post") == ["report_note", reporter, subject, board, visible] && reporter_row["data"]["comment"] == "Report reason &amp; café"
    orphan_row = find.call("log_reported_comments", orphan_note)
    raise "Orphan report guessed a post" if orphan_row.key?("post") || orphan_row["data"]["id_report"] != 7_000_000
    note = find.call("log_comments", note_id)
    raise "Staff note links or text lost" unless note.values_at("kind", "actor", "member", "post") == ["report_note", actor, subject, visible] && note["data"]["id_notice"] == report_id && note["data"]["body"] == "Independent staff follow-up"
    raise "Staff dashboard note lost" unless find.call("log_comments", standalone_id)["data"]["body"] == "Staff dashboard note"
    warning = find.call("log_comments", warning_id)
    raise "Warning metadata lost" unless warning.values_at("kind", "actor", "member") == ["warning", actor, subject] && warning["data"].values_at("counter", "id_notice", "body") == [-10, notice, "Warning reason café &amp; evidence"]
    states = rows.select { |row| row["table"] == "messages" }.to_h { |row| [row["id"], row["kind"]] }
    raise "Post retention state incorrectly inferred" unless states.slice(waiting, first_pending, pending_reply, removed, recycled_post) == { waiting => "pending", first_pending => "pending", pending_reply => "pending", removed => "removed", recycled_post => "removed" } &&
      [visible, orphan, moved, hidden_only].none? { |id| states.key?(id) }
    whole_removed = find.call("messages", removed)
    reply_removed = find.call("messages", recycled_post)
    raise "Recycle report missing prior board/topic evidence" unless whole_removed["data"]["id_previous_board"] == board && whole_removed["forum"] == board &&
      reply_removed["data"]["id_previous_topic"] == topic && reply_removed["topic"] == topic && reply_removed["data"]["id_board"] == recycle
    text = rows.to_json + issues.to_json
    raise "Sensitive source column or out-of-scope text leaked" if text.include?("EXCLUDED") || text.include?("192.0.2.") || text.include?("dedicated-email@example.invalid") || text.include?('"password"')
    raise "Synthetic history row exceeded size budget" unless rows.all? { |row| JSON.generate(row).bytesize <= 512 * 1024 }
    rows.each { |row| BoardMove::HistoryRecord.build(row, engine: engine, origin: "a" * 32) }
    raise "Expected omitted-data notices missing" unless issues.any? { |_, id, reason| id == action_id && reason.include?("sensitive") } && issues.any? { |_, id, reason| id == warning_id && reason.include?("notification") }
  end
  raise "History fixture committed" if db.query("SELECT id_report FROM {prefix}log_reported WHERE subject='Reported original'").rows.any?

  # Deliberately limited schema with no extra, report or recycle tables and no
  # optional icon/first-message columns. No adapter query should require them.
  prefix = "rb_history_limited_"
  limited = BoardTransfer::Database.new(connection, prefix)
  abort "Choose another disposable database; limited fixture tables exist" unless limited.table_names.empty?
  created = []
  begin
    limited.query("CREATE TABLE {prefix}log_actions (id_action INT PRIMARY KEY,id_log INT,log_time INT,id_member INT,action VARCHAR(30)) ENGINE=InnoDB")
    created << "log_actions"
    limited.query("CREATE TABLE {prefix}boards (id_board INT PRIMARY KEY) ENGINE=InnoDB")
    created << "boards"
    limited.query("CREATE TABLE {prefix}topics (id_topic INT PRIMARY KEY,id_board INT,approved INT) ENGINE=InnoDB")
    created << "topics"
    limited.query("CREATE TABLE {prefix}messages (id_msg INT PRIMARY KEY,id_topic INT,id_board INT,id_member INT,poster_time INT,approved INT,body TEXT) ENGINE=InnoDB")
    created << "messages"
    limited.query("INSERT INTO {prefix}log_actions VALUES (1,1,1,2,'lock')")
    limited.query("INSERT INTO {prefix}boards VALUES (5)")
    limited.query("INSERT INTO {prefix}topics VALUES (6,5,0)")
    limited.query("INSERT INTO {prefix}messages VALUES (7,6,5,8,2,0,'Pending minimal fixture')")
    # Database table_names is cached; use a fresh wrapper after fixture DDL.
    rows, = history(BoardTransfer::Database.new(connection, prefix), engine)
    raise "Limited schema failed" unless rows.map { |row| row.values_at("kind", "id") }.sort == [["moderation", 1], ["pending", 7]]
    # The source database can be latin1. PHP serialized lengths are byte
    # lengths in the native column, before the bridge's UTF-8 conversion.
    limited.query("ALTER TABLE {prefix}log_actions ADD COLUMN extra TEXT CHARACTER SET latin1")
    if engine == "smf20"
      raw = php({ "reason" => "Café".encode(Encoding::ISO_8859_1) })
      charset = "latin1"
    else
      raw = JSON.generate({ "reason" => "Café" })
      charset = "utf8mb4"
    end
    limited.query("INSERT INTO {prefix}log_actions VALUES (2,1,1,2,'modify',CONVERT(X'#{raw.unpack1('H*')}' USING #{charset}))")
    rows, = history(BoardTransfer::Database.new(connection, prefix), engine)
    raise "Legacy encoded extra text changed" unless rows.find { |row| row["table"] == "log_actions" && row["id"] == 2 }&.dig("data", "reason") == "Café"
  ensure
    created.reverse_each { |table| limited.query("DROP TABLE {prefix}#{table}") }
  end
  puts "#{engine}: historical actions, warnings, reports/notes, pending and recycled text, sensitive exclusions, batch and limited schemas passed"
ensure
  connection.close
end
