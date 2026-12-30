#!/usr/bin/env ruby
require "trilogy"
require "json"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_history"
require_relative "../../lib/board_move/history_record"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB history prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a nonempty dedicated prefix" unless /\A[a-zA-Z0-9_]{1,40}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

def check(value, message)
  raise message unless value
end

def packed(*values)
  args = values.each_with_index.map do |value, index|
    literal = case value
    when String then "s:#{value.bytesize}:\"#{value}\";"
    when Integer then "i:#{value};"
    when true then "b:1;"
    when false then "b:0;"
    when nil then "N;"
    end
    "i:#{index};#{literal}"
  end
  "a:#{values.size}:{#{args.join}}"
end

def record(rows, table, id)
  rows.find { |row| row["table"] == table && row["id"] == id } or raise "Missing #{table} #{id}"
end

begin
  modern = engine != "phpbb30"
  log_post = %w[phpbb32 phpbb33].include?(engine)
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "History test tables already exist")
  check(BoardMove::PhpbbHistory.new(db, engine).read(issue: ->(*) {}).to_a.empty?, "Missing tables should be harmless")
  db.query("CREATE TABLE {prefix}users (user_id INT UNSIGNED PRIMARY KEY)")
  db.query("CREATE TABLE {prefix}forums (forum_id INT UNSIGNED PRIMARY KEY)")
  deletion_fields = modern ? ", topic_delete_time INT DEFAULT 1550000004, topic_delete_user INT DEFAULT 2, topic_delete_reason VARCHAR(255) DEFAULT 'Whole-topic removal reason'" : ""
  topic_state = modern ? :topic_visibility : :topic_approved
  db.query("CREATE TABLE {prefix}topics (topic_id INT UNSIGNED PRIMARY KEY, forum_id INT DEFAULT 7, topic_moved_id INT DEFAULT 0, #{topic_state} TINYINT DEFAULT 1#{deletion_fields})")
  visibility = modern ? "post_visibility TINYINT NOT NULL, post_delete_time INT DEFAULT 0, post_delete_user INT DEFAULT 0, post_delete_reason VARCHAR(255) DEFAULT ''" : "post_approved TINYINT NOT NULL"
  db.query(<<~SQL)
    CREATE TABLE {prefix}posts (
      post_id INT UNSIGNED PRIMARY KEY, forum_id INT UNSIGNED NOT NULL, topic_id INT UNSIGNED NOT NULL,
      poster_id INT UNSIGNED NOT NULL, post_time INT UNSIGNED DEFAULT 1550000000, post_username VARCHAR(255) DEFAULT '',
      post_subject VARCHAR(255) DEFAULT '', post_text MEDIUMTEXT NOT NULL, poster_ip VARCHAR(40) DEFAULT '203.0.113.42',
      bbcode_uid VARCHAR(8) DEFAULT 'abc123', bbcode_bitfield VARCHAR(255) DEFAULT '', enable_bbcode TINYINT DEFAULT 1,
      post_attachment TINYINT DEFAULT 0, post_edit_time INT DEFAULT 0, post_edit_user INT DEFAULT 0,
      post_edit_reason VARCHAR(255) DEFAULT '', post_edit_count INT DEFAULT 0, #{visibility}
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
  SQL
  log_column = log_post ? ", post_id INT DEFAULT 0" : ""
  db.query(<<~SQL)
    CREATE TABLE {prefix}log (
      log_id INT UNSIGNED PRIMARY KEY, log_type TINYINT NOT NULL, user_id INT DEFAULT 2, forum_id INT DEFAULT 7,
      topic_id INT DEFAULT 8, reportee_id INT DEFAULT 0, log_time INT DEFAULT 1550000001,
      log_operation VARCHAR(255) NOT NULL, log_ip VARCHAR(40) DEFAULT '203.0.113.42', log_data MEDIUMTEXT NOT NULL#{log_column}
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
  SQL
  db.query("CREATE TABLE {prefix}warnings (warning_id INT UNSIGNED PRIMARY KEY, user_id INT NOT NULL, post_id INT DEFAULT 0, log_id INT DEFAULT 0, warning_time INT DEFAULT 1550000002)")
  snapshot = if modern
    ", reported_post_text MEDIUMTEXT NULL, reported_post_uid VARCHAR(8) DEFAULT 'report01', reported_post_bitfield VARCHAR(255) DEFAULT 'Cw==', reported_post_enable_bbcode TINYINT DEFAULT 1, reported_post_enable_smilies TINYINT DEFAULT 0, reported_post_enable_magic_url TINYINT DEFAULT 1"
  else
    ""
  end
  db.query(<<~SQL)
    CREATE TABLE {prefix}reports (
      report_id INT UNSIGNED PRIMARY KEY, reason_id INT DEFAULT 1, post_id INT DEFAULT 9, pm_id INT DEFAULT 0,
      user_id INT DEFAULT 4, user_notify TINYINT DEFAULT 1, report_closed TINYINT DEFAULT 0,
      report_time INT DEFAULT 1550000003, report_text MEDIUMTEXT NOT NULL#{snapshot}
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
  SQL
  db.query("CREATE TABLE {prefix}reports_reasons (reason_id INT UNSIGNED PRIMARY KEY, reason_title VARCHAR(255), reason_description TEXT) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4")
  db = BoardTransfer::Database.new(connection, prefix)
  [1, 2, 3, 4].each { |id| db.insert("users", user_id: id) }
  db.insert("forums", forum_id: 7)
  db.insert("topics", topic_id: 8)
  db.insert("topics", topic_id: 16, topic_state => 0)
  db.insert("topics", topic_id: 18, topic_state => 0, topic_moved_id: 8)
  db.insert("topics", topic_id: 19, topic_state => 0, forum_id: 999)
  db.insert("reports_reasons", reason_id: 1, reason_title: "Other", reason_description: "A local reason")
  state = modern ? :post_visibility : :post_approved
  post = { forum_id: 7, topic_id: 8, poster_id: 3 }
  db.insert("posts", post.merge(post_id: 9, state => 1, post_text: "Current approved body"))
  db.insert("posts", post.merge(post_id: 10, state => 0, post_text: "A pending post &amp; a reason", post_attachment: 1))
  db.insert("posts", post.merge(post_id: 13, state => 1, forum_id: 999, topic_id: 999, post_text: "Orphan approved body"))
  db.insert("posts", post.merge(post_id: 14, state => 0, forum_id: 999, topic_id: 999, poster_id: 1, post_text: "Explicit pending anonymous post", post_username: "Former guest"))
  db.insert("posts", post.merge(post_id: 16, state => 1, topic_id: 16, post_text: "Reply in pending topic"))
  db.insert("posts", post.merge(post_id: 18, state => 1, topic_id: 18, post_text: "Moved placeholder body"))
  db.insert("posts", post.merge(post_id: 19, state => 1, topic_id: 19, forum_id: 999, post_text: "Orphan topic reply body"))
  db.insert("posts", post.merge(post_id: 20, state => 1, topic_id: 16, forum_id: 999, post_text: "Mismatched topic reply body"))
  if modern
    db.insert("topics", topic_id: 15, topic_state => 2)
    db.insert("posts", post.merge(post_id: 11, topic_id: 15, state => 2, post_text: "Soft deleted &amp; body", post_delete_time: 1550000004, post_delete_user: 2, post_delete_reason: "Removal reason"))
    db.insert("posts", post.merge(post_id: 12, state => 3, post_text: "Edited and held", post_edit_time: 1550000005, post_edit_user: 2, post_edit_reason: "Awaiting approval"))
    db.insert("posts", post.merge(post_id: 17, state => 1, topic_id: 15, post_text: "Approved reply in removed topic"))
  end

  log = { log_type: 1 }
  log[:post_id] = 9 if log_post
  deletion = modern ? "LOG_SOFTDELETE_POST" : "LOG_DELETE_POST"
  db.insert("log", log.merge(log_id: 1, log_operation: deletion, log_data: packed("Summer post", "Member", "Reason for removal")))
  db.insert("log", log.merge(log_id: 2, log_operation: "LOG_BAN_IP", log_data: packed("Reason for ban", "198.51.100.18")))
  db.insert("log", log.merge(log_id: 3, log_operation: "LOG_PM_REPORT_CLOSED", log_data: packed("Secret PM subject")))
  db.insert("log", log.merge(log_id: 4, log_type: 0, log_operation: "LOG_CONFIG_SECURITY", log_data: packed("Secret setting")))
  db.insert("log", log.merge(log_id: 5, log_type: 2, log_operation: "LOG_ERROR", log_data: packed("Secret diagnostic")))
  db.insert("log", log.merge(log_id: 6, log_type: 3, log_operation: "LOG_USER_UPDATE_EMAIL", log_data: packed("Secret email")))
  warning_text = "Staff warning with UTF-8 café, \"quotes\" and a line\nbreak"
  db.insert("log", log.merge(log_id: 7, log_type: 3, reportee_id: 3, log_operation: "LOG_USER_WARNING_BODY", log_data: packed(warning_text)))
  db.insert("log", log.merge(log_id: 8, log_type: 3, reportee_id: 3, log_operation: "LOG_USER_GENERAL", log_data: packed("Private staff note &amp; text")))
  db.insert("log", log.merge(log_id: 9, log_operation: "LOG_LOCK", log_data: 'a:1:{i:0;O:13:"HiddenPayload":0:{}}'))
  db.insert("log", log.merge(log_id: 10, log_operation: "LOG_UNLOCK", log_data: packed("Topic", "Unexpected secret")))
  db.insert("log", log.merge(log_id: 11, log_type: 3, reportee_id: 4, log_operation: "LOG_USER_WARNING_BODY", log_data: packed("Earlier warning body")))
  db.insert("log", log.merge(log_id: 12, log_operation: "LOG_POST_EDITED", log_data: packed("Edited subject", "Author", "Exact edit reason")))
  db.insert("log", log.merge(log_id: 13, log_operation: "LOG_PLUGIN_PRIVATE", log_data: packed("Unknown secret")))
  db.insert("log", log.merge(log_id: 14, log_operation: "LOG_BAN_EMAIL", log_data: packed("Reason for address ban", "hidden@example.test")))
  db.insert("warnings", warning_id: 20, user_id: 3, post_id: 9, log_id: 7)
  db.insert("warnings", warning_id: 21, user_id: 3, post_id: 999, log_id: 99)
  db.insert("warnings", warning_id: 22, user_id: 3, log_id: 11) # mismatched reportee must not acquire reason
  report = { report_text: "Complaint &amp; text", report_closed: 1 }
  report[:reported_post_text] = '<t>Reported prior &amp; <B>version</B></t>' if modern
  db.insert("reports", report.merge(report_id: 30))
  db.insert("reports", report.merge(report_id: 31, post_id: 999, reason_id: 99))
  db.insert("reports", report.merge(report_id: 32, post_id: 0, pm_id: 88, report_text: "Secret PM report"))
  db.insert("reports", report.merge(report_id: 33, post_id: 9, pm_id: 88, report_text: "Secret mixed PM report"))
  if modern
    db.insert("reports", report.merge(report_id: 34, reported_post_text: "x" * (530 * 1024)))
    db.insert("reports", report.merge(report_id: 35, report_text: "\\" * (300 * 1024), reported_post_text: "Smaller exact snapshot"))
  end

  issues = []
  issue = ->(*args) { issues << args }
  before = db.query("SELECT log_id,log_data FROM {prefix}log ORDER BY log_id").rows
  adapter = BoardMove::PhpbbHistory.new(db, engine)
  rows = db.snapshot { adapter.read(issue: issue).to_a }
  check(before == db.query("SELECT log_id,log_data FROM {prefix}log ORDER BY log_id").rows, "Native log modified")
  check(rows.all? { |row| JSON.generate(row).bytesize <= 512 * 1024 }, "Oversize record escaped")
  rows.each { |row| BoardMove::HistoryRecord.build(row, engine: engine, origin: '1' * 32) }
  contents = JSON.generate([rows, issues])
  ["203.0.113.42", "198.51.100.18", "hidden@example.test", "Secret", "HiddenPayload", "Unexpected secret", "Unknown secret", "Current approved body", "Orphan approved body", "Moved placeholder body", "Orphan topic reply body", "Mismatched topic reply body", "log_data", "log_ip", "poster_ip"].each do |text|
    check(!contents.include?(text), "Excluded content escaped: #{text}")
  end
  deleted = record(rows, "log", 1)
  check(deleted["data"]["reason"] == "Reason for removal" && deleted["actor"] == 2 && deleted["forum"] == 7 && deleted["topic"] == 8, "Missing removal log attribution")
  check(deleted["post"] == (log_post ? 9 : nil), "Version-specific post link inaccurate")
  check(record(rows, "log", 2)["data"]["reason"] == "Reason for ban", "Ban reason lost")
  warning = record(rows, "warnings", 20)
  check(warning["data"]["reason"] == warning_text && warning["actor"] == 2 && warning["member"] == 3 && warning["post"] == 9,
    "Warning reason or linkage inaccurate")
  check(!rows.any? { |r| r["table"] == "log" && r["id"] == 7 }, "Warning body duplicated")
  missing = record(rows, "warnings", 21)
  check(missing["data"]["log_id"] == 99 && missing["data"]["post_id"] == 999 && !missing.key?("post") && !missing.key?("actor"), "Unresolved warning references inaccurate")
  check(!record(rows, "warnings", 22)["data"].key?("reason"), "Mismatched warning body linked")
  check(record(rows, "log", 11)["kind"] == "warning" && record(rows, "log", 11)["member"] == 4, "Independent retained warning body lost")
  note = record(rows, "log", 8)
  check(note["kind"] == "report_note" && note["data"]["note"] == "Private staff note &amp; text", "Staff note lost")
  check(record(rows, "log", 12)["data"]["reason"] == "Exact edit reason", "Edit reason lost")
  check(record(rows, "log", 9)["data"]["log_operation"] == "LOG_LOCK", "Malformed log metadata lost")
  item = record(rows, "reports", 30)
  check(item["actor"] == 4 && item["member"] == 3 && item["post"] == 9 && item["forum"] == 7 && item["topic"] == 8, "Report links inaccurate")
  check(item["data"].slice("report_text", "reason_title", "reason_description", "report_closed") == {
    "report_text" => "Complaint &amp; text", "reason_title" => "Other", "reason_description" => "A local reason", "report_closed" => 1 }, "Report content lost")
  check(item["data"]["reported_post_text"] == (modern ? report[:reported_post_text] : nil), "Snapshot missing or fabricated")
  check(!record(rows, "reports", 31).key?("post"), "Missing post was linked")
  check(rows.count { |r| r["table"] == "reports" } == (modern ? 4 : 2), "Private report retained")
  pending = record(rows, "posts", 10)
  check(pending["kind"] == "pending" && pending["data"]["post_text"] == "A pending post &amp; a reason", "Pending text lost")
  guest = record(rows, "posts", 14)
  check(guest["kind"] == "pending" && !guest.key?("actor") && !guest.key?("member") && !guest.key?("forum") && !guest.key?("topic"), "Orphan or anonymous identity inferred")
  inherited = record(rows, "posts", 16)
  check(inherited["kind"] == "pending" && inherited["data"]["inherited_topic_state"] == true &&
    inherited["data"]["post_text"] == "Reply in pending topic" && inherited["data"][topic_state.to_s] == 0 &&
    inherited["time"] == 0 && !inherited.key?("actor"), "Inherited pending state lost or actor/time inferred")
  if modern
    removed = record(rows, "posts", 11)
    check(removed["kind"] == "removed" && removed["actor"] == 2 && removed["data"]["post_delete_reason"] == "Removal reason" && removed["time"] == 1550000004, "Removal evidence inaccurate")
    check(removed["data"]["topic_delete_reason"] == "Whole-topic removal reason", "Matching whole-topic removal reason lost")
    held = record(rows, "posts", 12)
    check(held["kind"] == "pending" && held["actor"] == 2 && held["time"] == 1550000005 && !held["data"].key?("topic_delete_reason"), "Reapproval metadata inaccurate")
    check(record(rows, "reports", 34)["data"]["report_text"] == "Complaint &amp; text" && !record(rows, "reports", 34)["data"].key?("reported_post_text"), "Oversize snapshot handled incorrectly")
    check(record(rows, "reports", 35)["data"]["reported_post_text"] == "Smaller exact snapshot" && !record(rows, "reports", 35)["data"].key?("report_text"), "JSON escaped oversize handling lost remaining snapshot")
    inherited_removed = record(rows, "posts", 17)
    check(inherited_removed["kind"] == "removed" && inherited_removed["data"]["inherited_topic_state"] == true &&
      inherited_removed["data"]["post_text"] == "Approved reply in removed topic" && inherited_removed["actor"] == 2 &&
      inherited_removed["data"]["topic_delete_reason"] == "Whole-topic removal reason", "Inherited deletion evidence lost")
  end
  check(issues.any? { |row| row[2].include?("unsupported phpBB log arguments") }, "Unsupported payload not reported")
  check(issues.any? { |row| row[2].include?("matching phpBB warning log unavailable") }, "Missing warning linkage not reported")

  # Deliberately limited legacy schema: do not infer a report type when pm_id
  # is missing, and keep metadata-only log and warning records readable.
  db.query("ALTER TABLE {prefix}reports DROP COLUMN pm_id")
  db.query("ALTER TABLE {prefix}log DROP COLUMN log_data")
  db.query("ALTER TABLE {prefix}topics DROP COLUMN topic_moved_id")
  db = BoardTransfer::Database.new(connection, prefix)
  limited_issues = []
  limited = db.snapshot { BoardMove::PhpbbHistory.new(db, engine).read(issue: ->(*args) { limited_issues << args }).to_a }
  check(limited.none? { |row| row["table"] == "reports" }, "Ambiguous report schema emitted data")
  check(limited.none? { |row| row["table"] == "posts" && [16, 17].include?(row["id"]) }, "Incomplete inherited context emitted text")
  check(record(limited, "log", 1)["data"]["log_operation"] == deletion, "Metadata-only schema failed")
  check(limited_issues.any? { |row| row[2].include?("incomplete phpBB reports history schema") }, "Incomplete reports schema not reported")
  puts "#{engine}: #{rows.size} historical rows; exact warnings, notes, reports, explicit post holds, private exclusion, bounded decoding, optional schema and read-only snapshot verified"
ensure
  connection.close
end
