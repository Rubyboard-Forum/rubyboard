#!/usr/bin/env ruby
# Use an unused disposable prefix. HISTORY_TEMPLATE_PREFIX can clone the
# table structures of a stock MyBB installation, with no row copies.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/history_record"
require_relative "../../lib/board_move/mybb_history"

abort "Set DISPOSABLE_TEST=yes for synthetic history fixtures" unless ENV["DISPOSABLE_TEST"] == "yes"
engine, prefix = ARGV
abort "Use mybb18 and an unused disposable prefix" unless engine == "mybb18" && prefix && /\A[a-zA-Z0-9_]{1,24}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
template = ENV["HISTORY_TEMPLATE_PREFIX"]
abort "Invalid native template prefix" if template && !/\A[a-zA-Z0-9_]{1,40}\z/.match?(template)
db = BoardTransfer::Database.new(connection, prefix)
abort "Disposable prefix must be unused" unless db.table_names.empty?
if template
  %w[moderatorlog warnings warningtypes reportedcontent reportreasons posts threads forums].each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
else
  tables = {
    "moderatorlog" => "uid INT, dateline INT UNSIGNED, fid SMALLINT, tid INT, pid INT, action TEXT, data TEXT, ipaddress VARBINARY(16)",
    "warnings" => "wid INT UNSIGNED PRIMARY KEY, uid INT, tid INT, pid INT, title VARCHAR(120), points SMALLINT, dateline INT UNSIGNED, issuedby INT, expires INT UNSIGNED, expired TINYINT, daterevoked INT UNSIGNED, revokedby INT, revokereason TEXT, notes TEXT",
    "warningtypes" => "tid INT UNSIGNED PRIMARY KEY, title VARCHAR(120), points SMALLINT, expirationtime INT UNSIGNED",
    "reportedcontent" => "rid INT UNSIGNED PRIMARY KEY, id INT, id2 INT, id3 INT, uid INT, reportstatus TINYINT, reasonid SMALLINT, reason VARCHAR(250), type VARCHAR(50), reports INT, reporters TEXT, dateline INT UNSIGNED, lastreport INT UNSIGNED",
    "reportreasons" => "rid INT UNSIGNED PRIMARY KEY, title VARCHAR(250), appliesto VARCHAR(250)",
    "posts" => "pid INT UNSIGNED PRIMARY KEY, tid INT, fid SMALLINT, uid INT, username VARCHAR(120), subject VARCHAR(120), message TEXT, dateline INT UNSIGNED, visible TINYINT, edituid INT, edittime INT UNSIGNED, editreason VARCHAR(150), ipaddress VARBINARY(16)",
    "threads" => "tid INT UNSIGNED PRIMARY KEY, fid SMALLINT, subject VARCHAR(120), visible TINYINT, closed VARCHAR(30), notes TEXT",
    "forums" => "fid SMALLINT UNSIGNED PRIMARY KEY, name VARCHAR(120), type CHAR(1), linkto VARCHAR(180), description TEXT, parentlist TEXT, rules TEXT, password VARCHAR(50)"
  }
  tables.each { |table, shape| db.query("CREATE TABLE {prefix}#{table} (#{shape}) ENGINE=InnoDB DEFAULT CHARACTER SET=utf8mb4") }
end
# Non-history tables must never be selected, even if a plugin stores private
# material there. These synthetic sentinels deliberately have no valid schema.
%w[privatemessages adminlog].each do |table|
  db.query("CREATE TABLE {prefix}#{table} (secret TEXT NOT NULL) ENGINE=InnoDB")
  db.insert(table, secret: "EXCLUDED_PRIVATE_SENTINEL")
end

# Observe adapter SQL and run under a read-only transaction, in addition to
# checking that package rows conform to the shared historical record shape.
class HistoryReadObserver
  attr_reader :statements
  def initialize(db)
    @db, @statements = db, []
  end
  def table_names = @db.table_names
  def query(sql)
    @statements << sql
    @db.query(sql)
  end
end

def observe(db)
  observer = HistoryReadObserver.new(db)
  records, notes = [], []
  db.snapshot do
    BoardMove::MybbHistory.new(observer, "mybb18").read(issue: ->(kind,id,reason) { notes << [kind,id,reason] }) do |row|
      BoardMove::HistoryRecord.build(row, engine: "mybb18", origin: "a" * 32)
      records << row
    end
  end
  raise "History selected hidden columns or private tables" if observer.statements.any? { |sql| sql.match?(/\b(?:ipaddress|privatemessages|adminlog|password)\b/i) }
  [records, notes]
end

def moderator(db, time, action, packed, **extra)
  db.insert("moderatorlog", { uid: 41, dateline: time, fid: 1, tid: 10, pid: 100, action: action, data: packed, ipaddress: "IP_SENTINEL" }.merge(extra))
end

def post(db, id, tid, fid, state, body, **extra)
  db.insert("posts", { pid: id, tid: tid, fid: fid, uid: 8, username: "Writer", subject: "Post #{id}", message: body,
    dateline: 1_700_000_000 + id, visible: state, edituid: 0, edittime: 0, editreason: "", ipaddress: "IP_SENTINEL" }.merge(extra))
end

time = 1_700_000_000
# Identical source records must remain distinct despite lacking native PKs.
2.times { moderator(db, time, "Deleted selected posts", 'a:1:{s:4:"pids";a:2:{i:0;i:101;i:1;s:3:"102";}}') }
moderator(db, time+1, "Edited user", 'a:3:{s:3:"uid";s:1:"8";s:8:"username";s:6:"Writer";s:8:"password";s:11:"SECRET_TEST";}', fid: 0, tid: 0, pid: 0)
moderator(db, time+2, "Managed announcement", 'a:2:{s:3:"aid";i:55;s:7:"subject";s:4:"Club";}', fid: 0, tid: 0, pid: 0)
moderator(db, time+3, "Malformed metadata", 'O:8:"stdClass":0:{}')
moderator(db, time+4, "Unknown nested metadata", 'a:1:{s:5:" pmid";a:1:{i:0;s:11:"SECRET_TEST";}}')
moderator(db, time+5, "Deleted thread", 'a:1:{s:14:"thread_subject";s:11:"Old thread!";}')
251.times { |i| moderator(db, time+10+i, "Repeated stock action", 'a:0:{}') }

# Both present-day configured reason labels and raw original record notes.
db.insert("warningtypes", tid: 9, title: "Configured warning", points: 6, expirationtime: 0)
warning = { wid: 501, uid: 8, tid: 9, pid: 100, title: "", points: 5, dateline: time, issuedby: 41,
  expires: time+86_400, expired: 0, daterevoked: 0, revokedby: 0, revokereason: "", notes: "Staff café & notes\nSecond line" }
db.insert("warnings", warning)
db.insert("warnings", warning.merge(wid: 502, tid: 0, pid: 999, title: "Custom reason", issuedby: 42, expired: 1,
  daterevoked: time+12, revokedby: 43, revokereason: "Revoked after discussion", notes: "Original private warning reason"))
db.insert("warnings", warning.merge(wid: 503, tid: 999, pid: 0, notes: "Definition no longer present"))

db.insert("reportreasons", rid: 3, title: "Configured report", appliesto: "post")
report = { rid: 601, id: 100, id2: 10, id3: 1, uid: 42, reportstatus: 0, reasonid: 3, reason: "Report café & reason", type: "post",
  reports: 2, reporters: 'a:2:{i:0;i:42;i:1;s:2:"43";}', dateline: time, lastreport: time+10 }
db.insert("reportedcontent", report)
db.insert("reportedcontent", report.merge(rid: 602, id: 999, reportstatus: 1, reasonid: 5, reason: "Closed historical note", type: "", reporters: 'O:8:"stdClass":0:{}'))
db.insert("reportedcontent", report.merge(rid: 603, type: "private_message", reason: "EXCLUDED_PRIVATE_SENTINEL"))
db.insert("reportedcontent", report.merge(rid: 604, type: "profile", reason: "EXCLUDED_PRIVATE_SENTINEL"))
db.insert("reportedcontent", report.merge(rid: 605, reports: 5, reporters: 'a:2:{i:0;i:42;i:1;i:42;}'))

[[1,"f",""],[2,"c",""],[3,"f","https://example.invalid"],[4,"f",""]].each do |fid,type,link|
  db.insert("forums", fid: fid, name: "Forum #{fid}", type: type, linkto: link, description: "", parentlist: "", rules: "", password: "SECRET_TEST")
end
[[10,1,1,"0"],[11,1,0,"0"],[12,1,-1,"0"],[13,1,0,"moved|10"],[14,2,0,"0"],[15,3,-1,"0"],[16,4,1,"0"],[17,1,2,"0"]].each do |tid,fid,state,closed|
  db.insert("threads", tid: tid, fid: fid, subject: "Thread #{tid}", visible: state, closed: closed, notes: "")
end
post(db,100,10,1,1,"VISIBLE_POST_SENTINEL")
post(db,101,10,1,0,"Pending café & text\nSecond line", edituid: 41, edittime: time+500, editreason: "Latest retained edit")
post(db,102,10,1,-1,"Soft deleted post")
post(db,103,10,1,2,"UNKNOWN_STATE_SENTINEL")
post(db,110,11,1,1,"Post under explicitly unapproved topic")
post(db,111,11,1,-1,"Deleted post under pending topic")
post(db,120,12,1,1,"Post under soft deleted topic")
post(db,121,12,1,0,"Pending post under soft deleted topic")
post(db,130,13,1,0,"MOVED_POST_SENTINEL")
post(db,131,999,1,-1,"ORPHAN_POST_SENTINEL")
post(db,132,10,4,0,"MISMATCHED_FORUM_SENTINEL")
post(db,133,14,2,0,"CATEGORY_POST_SENTINEL")
post(db,134,15,3,-1,"LINK_POST_SENTINEL")
post(db,135,16,4,1,"RESTRICTED_VISIBLE_POST_SENTINEL")
post(db,136,17,1,0,"AMBIGUOUS_THREAD_SENTINEL")

before = %w[moderatorlog warnings reportedcontent posts].to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0,0)] }
# Recreate the Database so table_names sees the completed new fixture.
db = BoardTransfer::Database.new(connection, prefix)
rows, notes = observe(db)
again, _ = observe(db)
raise "Non-deterministic moderator identities or native values" unless rows == again
raise "Native history tables changed" unless before == before.keys.to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0,0)] }
mods = rows.select { |row| row["kind"] == "moderation" }
raise "Moderator pagination or duplicate rows lost" unless mods.size == 258 && mods.map { |row| row["id"] } == (1..258).to_a
same = mods.select { |row| row.dig("data","action") == "Deleted selected posts" }
raise "Duplicate moderator actions coalesced or post references lost" unless same.size == 2 && same.all? { |row| row.dig("data","post_ids") == "101,102" && row["actor"] == 41 && row["post"] == 100 }
edit = mods.find { |row| row.dig("data","action") == "Edited user" }
raise "Native moderator target attribution lost" unless edit["member"] == 8 && edit.dig("data","target_username") == "Writer"
announcement = mods.find { |row| row.dig("data","action") == "Managed announcement" }
raise "Native announcement reference lost" unless announcement.dig("data","announcement_id") == 55 && announcement.dig("data","announcement_subject") == "Club"
raise "Deleted thread title lost" unless mods.any? { |row| row.dig("data","thread_subject") == "Old thread!" }
warning_rows = rows.select { |row| row["kind"] == "warning" }.to_h { |row| [row["id"],row] }
first = warning_rows.fetch(501)
raise "Warning evidence changed" unless first.dig("data","notes") == warning[:notes] && first.dig("data","type_title") == "Configured warning" && first.dig("data","points") == 5 && first.values_at("actor","member","forum","topic","post") == [41,8,1,10,100]
revoked = warning_rows.fetch(502)
raise "Revoked warning evidence changed" unless revoked.dig("data","revokereason") == "Revoked after discussion" && revoked.dig("data","revokedby") == 43 && revoked.dig("data","daterevoked") == time+12 && !revoked.key?("topic")
report_rows = rows.select { |row| row["kind"] == "report" }.to_h { |row| [row["id"],row] }
raise "Non-post report selected" unless report_rows.keys == [601,602,605]
first = report_rows.fetch(601)
raise "Native report evidence changed" unless first.dig("data","reason") == report[:reason] && first.dig("data","reason_title") == "Configured report" && first.dig("data","reporter_ids") == "42,43" && first.values_at("actor","member","forum","topic","post") == [42,8,1,10,100]
raise "Malformed reporter metadata leaked" if report_rows.fetch(602).dig("data","reporter_ids") || report_rows.fetch(602).key?("member")
raise "Count or duplicate named reporter evidence invented" unless report_rows.fetch(605).dig("data","reports") == 5 && report_rows.fetch(605).dig("data","reporter_ids") == "42,42"
held = rows.select { |row| %w[pending removed].include?(row["kind"]) }.to_h { |row| [row["id"],row] }
raise "Incorrect held post set" unless held.keys == [101,102,110,111,120,121]
raise "Pending/removal states conflated" unless held.select { |_,row| row["kind"] == "pending" }.keys == [101,110]
raise "Held post text or edit metadata lost" unless held[101].dig("data","message") == "Pending café & text\nSecond line" && held[101].dig("data","editreason") == "Latest retained edit" && !held[101].key?("actor")
raise "Prior revision invented" if rows.any? { |row| row["kind"] == "revision" }
raise "Raw private metadata leaked" if JSON.generate(rows).match?(/SECRET_TEST|IP_SENTINEL|EXCLUDED_PRIVATE_SENTINEL|VISIBLE_POST_SENTINEL|MOVED_POST_SENTINEL|ORPHAN_POST_SENTINEL|UNKNOWN_STATE_SENTINEL|MISMATCHED_FORUM_SENTINEL|CATEGORY_POST_SENTINEL|LINK_POST_SENTINEL|AMBIGUOUS_THREAD_SENTINEL/)
raise "Missing review notices" unless notes.any? { |_,_,reason| reason.include?("unknown MyBB moderator metadata") } && notes.any? { |_,_,reason| reason.include?("non-post") } && notes.any? { |_,_,reason| reason.include?("named reporters differ") } && notes.any? { |_,_,reason| reason.include?("orphaned, moved or ambiguous") }

# Reduced legacy test schema: no optional history tables or latest-edit
# metadata; explicit post visibility still works with verified context.
partial_prefix = "#{prefix}partial_"
partial = BoardTransfer::Database.new(connection, partial_prefix)
# The partial namespace has deliberately not been created by the full fixture.
abort "Partial fixture prefix already exists" unless partial.table_names.empty?
partial.query("CREATE TABLE {prefix}posts (pid INT PRIMARY KEY,tid INT,fid INT,visible TINYINT,message TEXT) ENGINE=InnoDB DEFAULT CHARACTER SET=utf8mb4")
partial.query("CREATE TABLE {prefix}threads (tid INT PRIMARY KEY,fid INT) ENGINE=InnoDB")
partial.query("CREATE TABLE {prefix}forums (fid INT PRIMARY KEY) ENGINE=InnoDB")
partial.insert("forums", fid: 1)
partial.insert("threads", tid: 1, fid: 1)
partial.insert("posts", pid: 1, tid: 1, fid: 1, visible: 0, message: "Explicit pending record")
partial.insert("posts", pid: 2, tid: 1, fid: 1, visible: 1, message: "Normal record")
partial.insert("posts", pid: 3, tid: 9, fid: 1, visible: -1, message: "Orphan record")
partial = BoardTransfer::Database.new(connection, partial_prefix)
partial_rows, partial_notes = observe(partial)
raise "Partial MyBB schema lost explicit pending evidence" unless partial_rows.size == 1 && partial_rows.first["kind"] == "pending" && partial_rows.first["time"] == 0 && partial_rows.first.dig("data","message") == "Explicit pending record" && !partial_rows.first.key?("member")
raise "Partial context not explained" unless partial_notes.any? { |_,_,reason| reason.include?("context incomplete") }
empty = BoardTransfer::Database.new(connection, "#{prefix}absent_")
raise "Absent native history tables produced evidence" unless observe(empty).first.empty?
connection.close
puts "mybb18: deterministic native history, exact notes and references, private-field exclusions, held states and limited-schema reading passed"
