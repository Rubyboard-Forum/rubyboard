#!/usr/bin/env ruby
# Requires a fresh installed stock MyBB with a unique lab prefix and no
# posts. The only administrator is a synthetic SmokeAdmin. No web listener.
require "open3"
require "pathname"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/mybb_post_drafts"
require_relative "../../lib/board_move/native_accounts"

abort "Use DISPOSABLE_TEST=yes and mybb18" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated prefix" unless /\A[A-Za-z0-9_]{1,28}\z/.match?(prefix)
socket = ENV.fetch("DB_SOCKET")
abort "Use a local socket" unless socket.start_with?("/") && File.socket?(socket)
app = Pathname.new(ENV.fetch("MYBB_ROOT")).realpath
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)

def page(actor, entry, query = "")
  script = File.expand_path("mybb_application_request.php", __dir__)
  html, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), script, actor, entry, query)
  raise "MyBB page failed: #{entry}" unless status.success? && !(html + err).match?(/Fatal error|Uncaught Error|internal SQL error/i)
  html
end

admin = ENV.fetch("MYBB_TEST_ADMIN", "SmokeAdmin")
abort "Use a fresh disposable installation" unless db.query("SELECT username FROM {prefix}users").rows == [[admin]] &&
  %w[posts threads attachments].all? { |table| db.query("SELECT 1 FROM {prefix}#{table} LIMIT 1").rows.empty? }
page(admin, "index.php")
%w[users forums threads posts attachments].each { |table| db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB") }
stamp = Time.now.to_i - 3600
accounts = BoardMove::NativeAccounts.new(db, "mybb18", SecureRandom.hex(16))
%w[DraftOwner DraftPeer].each_with_index do |name, index|
  accounts.add("id" => index + 1, "name" => name, "time" => stamp)
  db.update("users", "uid", accounts.ids.fetch(index + 1), usergroup: 2)
end
writer, peer = accounts.ids.values_at(1, 2)
forum = db.query("SELECT fid FROM {prefix}forums WHERE type='f' AND active=1 AND allowmycode=1 AND allowhtml=0 ORDER BY fid LIMIT 1").rows.first.fetch(0)
base = { uid: peer, fid: forum, username: "DraftPeer", subject: "Open discussion", dateline: stamp, visible: 1 }
topic = db.insert("threads", **base, notes: "", lastposter: "DraftPeer", lastposteruid: peer, lastpost: stamp)
opening = db.insert("posts", **base, tid: topic, message: "visiblefixtureword visiblefulltextword")
db.update("threads", "tid", topic, firstpost: opening)
page(admin, "rebuild")
adapter = BoardMove::MybbPostDrafts.new(db, "mybb18")
issues = []
issue = ->(kind, id, reason) { issues << [kind, id, reason] }
read = lambda do
  adapter.read(members: Set[writer, peer], forums: Set[forum], topics: Set[topic], issue: issue).to_a
end
draft = { "id" => 101, "member" => writer, "forum" => forum, "topic" => 0, "time" => stamp + 1,
  "subject" => "Private subject first", "body" => "[b]drafttopicword[/b]\n& <film> ☀ drafttopicfulltext", "markup" => "bbcode" }
reply = draft.merge("id" => 102, "topic" => topic, "subject" => "Private subject second",
  "body" => "[i]draftreplyword[/i] draftreplyfulltext")
write = ->(row) { adapter.write(row, issue: issue) || raise("Valid draft rejected: #{issues.last}") }
counters = lambda do
  [
    db.query("SELECT firstpost,uid,replies,lastpost,lastposteruid FROM {prefix}threads WHERE tid=#{topic}").rows,
    db.query("SELECT uid,postnum,threadnum FROM {prefix}users ORDER BY uid").rows,
    db.query("SELECT threads,posts,lastposttid,lastposteruid FROM {prefix}forums WHERE fid=#{forum}").rows,
    db.query("SELECT COUNT(*) FROM {prefix}mailqueue").rows,
    db.query("SELECT COUNT(*) FROM {prefix}threadsubscriptions").rows
  ]
end
baseline = counters.call

db.snapshot(write: true) do
  [draft, draft.merge("id" => 103), reply, reply.merge("id" => 104)].each { |row| write.call(row) }
  raise "Duplicate draft lost" unless read.call.map { |r| r.except("id") } == [draft, draft, reply, reply].map { |r| r.except("id") }
  raise "Clean draft warning" unless issues.empty?
  write.call(draft.merge("question" => "Poll?", "options" => "Red\nBlue", "days" => "3"))
  raise "Poll loss not reported" unless issues.size == 1 && issues.first.last.include?("poll")
  [draft.merge("member" => 999), draft.merge("forum" => 999), reply.merge("topic" => 999),
    reply.merge("time" => stamp - 1), draft.merge("subject" => "x" * 121), draft.merge("body" => "x" * 65536),
    draft.merge("body" => "bad\0text")].each do |bad|
    raise "Invalid destination or text written" if adapter.write(bad, issue: issue)
  end
  raise "Unrepresentable draft left rows" unless read.call.size == 5 && issues.size == 8
  issues.clear
  db.insert("posts", **base, tid: topic, message: "Deleted", visible: -1)
  db.insert("posts", **base, tid: topic, message: "Pending", visible: 0)
  db.insert("posts", **base, tid: topic, message: "Missing writer", visible: -2, uid: 999)
  db.insert("posts", **base, tid: topic, message: "Forum mismatch", visible: -2, fid: 999)
  db.insert("posts", **base, tid: 999, message: "Missing parent", visible: -2)
  bad = write.call(draft)
  db.update("posts", "pid", bad, uid: peer)
  # Deleted and moved topics are never reply destinations, even when a
  # caller has a stale copy of the published topic IDs.
  db.update("threads", "tid", topic, visible: -1)
  raise "Deleted parent accepted" if adapter.write(reply, issue: issue)
  raise "Replies under a deleted parent were exposed" unless read.call.size == 3
  db.update("threads", "tid", topic, visible: 1, closed: "moved|123")
  raise "Moved parent accepted" if adapter.write(reply, issue: issue)
  raise "Replies under a moved parent were exposed" unless read.call.size == 3
  db.update("threads", "tid", topic, closed: "")
  issues.clear
  raise "Malformed or deleted draft admitted" unless read.call.size == 5 && issues.size == 4
  raise "Private contents in warnings" unless issues.all? { |kind, id, reason| kind == "draft" && id.is_a?(Integer) && !reason.match?(/Private subject|drafttopicword/) }
  100.times { write.call(reply) }
  raise "Draft pagination changed" unless read.call.size == 105
end
raise "Rehearsal left private posts" unless read.call.empty? && counters.call == baseline
issues.clear
topic_post, reply_post = db.snapshot(write: true, commit: true) { [write.call(draft), write.call(reply)] }
draft_thread = db.query("SELECT tid FROM {prefix}threads WHERE firstpost=#{topic_post} AND uid=#{writer} AND visible=-2").rows.first.fetch(0)
raise "Draft changed native counters" unless counters.call == baseline
expected = [draft.merge("id" => topic_post), reply.merge("id" => reply_post)]
raise "Saved editor text changed" unless read.call == expected && issues.empty?

# Files are synthetic fixtures. A normal published attachment and private
# drafts share the same forum and one thread, so file IDs cannot grant access.
private_name = "draftfileword.txt"
secret = "privatefilebytes"
uploads = app.join("uploads")
abort "Use stock local uploads" unless uploads.realpath == uploads
attach = lambda do |pid, uid, name, data|
  filename = "post_#{uid}_#{SecureRandom.hex(16)}.attach"
  File.open(uploads.join(filename), File::WRONLY | File::CREAT | File::EXCL, 0o600) { |io| io.write(data) }
  db.insert("attachments", uid: uid, pid: pid, filename: name, attachname: filename, filetype: "text/plain",
    filesize: data.bytesize, dateuploaded: stamp, visible: 1)
end
public_file = attach.call(opening, peer, "public.txt", "publicfilebytes")
private_files = [topic_post, reply_post].map { |pid| attach.call(pid, writer, private_name, secret) }
page(admin, "rebuild")
raise "Rebuilding exposed draft activity" unless counters.call == baseline
raise "Rebuilding changed draft links" unless read.call == expected

pages = [["newthread.php", "action=editdraft&tid=#{draft_thread}", "drafttopicword"],
  ["newreply.php", "action=editdraft&pid=#{reply_post}", "draftreplyword"]]
listing = page("DraftOwner", "usercp.php", "action=drafts")
raise "Writer draft listing missing" unless [draft, reply].all? { |row| listing.include?(row["subject"]) }
pages.each_with_index do |(entry, query, word), index|
  html = page("DraftOwner", entry, query)
  raw = index == 0 ? "[b]#{word}[/b]" : "[i]#{word}[/i]"
  raise "Stock draft editor missing #{entry}" unless html.include?(raw) && html.include?(private_name)
  raise "Owner unable to read file" unless page("DraftOwner", "attachment.php", "aid=#{private_files[index]}") == secret
end
raise "Public file unavailable" unless page("DraftPeer", "attachment.php", "aid=#{public_file}") == "publicfilebytes"
raise "Public discussion unavailable" unless page("DraftPeer", "showthread.php", "tid=#{topic}").include?("visiblefixtureword")
# Stock recount includes visible attachments even if the post is a draft.
# Record this limitation explicitly, independently of access to the files.
count = db.query("SELECT attachmentcount FROM {prefix}threads WHERE tid=#{topic}").rows.first.first
if count == 2
  exposed = page("DraftPeer", "forumdisplay.php", "fid=#{forum}").include?("This thread contains 2 attachments.")
  puts "Stock recount includes the reply draft attachment. Forum listing shows that count: #{exposed}."
end
["DraftPeer", "guest", admin].each do |actor|
  hidden = /Private subject|drafttopicword|draftreplyword|draftfileword|privatefilebytes/
  pages.each do |entry, query, _|
    raise "Other user saw draft editor" if page(actor, entry, query).match?(hidden)
  end
  private_files.each_with_index do |aid, i|
    raise "Other user saw draft file" if page(actor, "attachment.php", "aid=#{aid}").match?(hidden)
    raise "Other user saw post file" if page(actor, "attachment.php", "pid=#{[topic_post, reply_post][i]}").match?(hidden)
  end
  [["usercp.php", "action=drafts"], ["usercp.php", "action=attachments"],
    ["showthread.php", "pid=#{topic_post}"], ["showthread.php", "pid=#{reply_post}"],
    ["showthread.php", "tid=#{topic}"], ["showthread.php", "tid=#{draft_thread}"],
    ["forumdisplay.php", "fid=#{forum}"]].each do |entry, query|
    raise "Other user saw draft contents in #{entry}" if page(actor, entry, query).match?(hidden)
  end
end
db.query("UPDATE {prefix}settings SET value='0' WHERE name='searchfloodtime'")
page(admin, "rebuild")
[%w[visiblefixtureword drafttopicword draftreplyword draftfileword], %w[visiblefulltextword drafttopicfulltext draftreplyfulltext]].each_with_index do |words, index|
  if index == 1 && !page(admin, "fulltext").include?("FULLTEXT_READY")
    puts "Stock full-text search unavailable."
    next
  end
  words.each do |word|
    result = page("DraftPeer", "search.php", "action=do_search&keywords=#{word}&postthread=1&showresults=posts&forums[]=all")
    ids = db.query("SELECT posts FROM {prefix}searchlog WHERE uid=#{peer} AND keywords='#{word}'").rows.flatten
    if word == words.first
      raise "Public search control failed" unless ids.first.to_s.split(",").include?(opening.to_s)
    else
      raise "Draft indexed by native search" unless ids.join.empty? && !result.include?(secret)
    end
  end
end
puts "MyBB unpublished new topics and replies passed rollback, ownership, editing, search, files and recount checks."
