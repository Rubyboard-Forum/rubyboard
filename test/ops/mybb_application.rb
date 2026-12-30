#!/usr/bin/env ruby
# Real PHP entry-point integration on a fresh stopped synthetic installation.
# The fixture deliberately changes only review settings/accounts it creates.
require "tmpdir"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

abort "Use DISPOSABLE_TEST=yes on a fresh isolated MyBB installation" unless ENV["DISPOSABLE_TEST"] == "yes"
abort "Use mybb18" unless ARGV == ["mybb18"]
APP = Pathname.new(ENV.fetch("MYBB_ROOT")).realpath
PREFIX = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty native prefix" unless /\A[A-Za-z0-9_]{1,40}\z/.match?(PREFIX)
ADMIN = ENV.fetch("MYBB_TEST_ADMIN", "SmokeAdmin")
PHP = ENV.fetch("PHP_BIN", "php")
BRIDGE = File.expand_path("../../bin/forum-move", __dir__)
REQUEST = File.expand_path("mybb_application_request.php", __dir__)
PUBLIC_TITLE = "Synthetic public discussion"
STAFF_TITLE = "Synthetic restricted discussion"
PUBLIC_WORD = "rbfixturepublicword"
STAFF_WORD = "rbfixturerestrictedword"
ARCHIVE_WORDS = %w[rbfixturehistorymoderation rbfixturehistorywarning rbfixturehistoryreport rbfixturehistoryrevision rbfixturehistorypending rbfixturehistoryremoved]
USERS = %w[HistoryMember HistoryStaff]


def assert(condition, message)
  raise message unless condition
end

def bridge(action, path, key:, apply: nil, receipt: nil, expect_success: true)
  env = { "OFFLINE_COPY" => "yes", "MEDIA_ROOT" => APP.to_s, "HISTORY_KEY_FILE" => key.to_s,
    "APPLY" => apply, "RECEIPT" => receipt&.to_s, "RESTORE_PROFILE_FIELDS" => "no" }
  out, err, status = Open3.capture3(env, BRIDGE, action, "mybb18", path.to_s)
  if expect_success
    raise "Bridge #{action} failed: #{err.strip}" unless status.success?
  else
    assert(!status.success?, "Bridge #{action} wrongly accepted an invalid key")
  end
  [out, err, status.success?]
end

def app_request(actor, entry, query = "", output:)
  html, stderr, status = Open3.capture3({ "MYBB_ROOT" => APP.to_s }, PHP, REQUEST, actor, entry, query)
  File.open(output, "wb", 0o600) { |file| file.write(html) }
  assert(status.success?, "PHP #{entry} failed for #{actor} (see synthetic fixture output)")
  assert(!html.match?(/Fatal error|Uncaught (?:Error|Exception)|MyBB has experienced an internal SQL error/i), "Native PHP error in #{entry} (see synthetic fixture output)")
  assert(!stderr.match?(/Fatal error|Uncaught (?:Error|Exception)/i), "Native PHP fatal diagnostic in #{entry}")
  assert(ARCHIVE_WORDS.none? { |word| html.include?(word) } || entry == "search.php", "Protected history appeared in a native page")
  html
end

def denied_page(html, word, title)
  assert(!html.include?(word) && !html.include?(title), "Restricted discussion leaked to an unauthorized native page")
  assert(html.match?(/do not have permission|Invalid (?:forum|thread)|password|closed/i), "Unexpected restricted-page response")
end

def build_package(dir)
  package = BoardMove::Package.new(dir)
  stamp = Time.now.to_i - 60
  package.write("rubyboard") do |out|
    BoardTransfer.new_file(package.discussions) do |file|
      discussion = BoardTransfer::Writer.new(file, "rubyboard")
      discussion.add("forum", id: 1, name: "Synthetic public forum")
      discussion.add("topic", id: 1, title: PUBLIC_TITLE, pinned: false, locked: false)
      discussion.add("post", id: 1, author: 1, name: USERS[0], body: "Public text #{PUBLIC_WORD} café.", time: stamp)
      discussion.add("post", id: 2, author: 2, name: USERS[1], body: "Public reply", time: stamp+1)
      discussion.add("forum", id: 2, name: "Synthetic staff forum")
      discussion.add("topic", id: 2, title: STAFF_TITLE, pinned: true, locked: true)
      discussion.add("post", id: 3, author: 2, name: USERS[1], body: "Staff-only text #{STAFF_WORD} café.", time: stamp+2)
      discussion.add("post", id: 4, author: 1, name: USERS[0], body: "Restricted reply", time: stamp+3)
      discussion.finish
    end
    out.add("section", id: 1, name: "Synthetic imported category", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "Public branch", access: "public")
    out.add("branch", id: 2, section: 1, parent: 0, position: 2, description: "Protected branch", access: "staff")
    USERS.each_with_index { |name,index| out.add("member", id: index+1, name: name, time: stamp, signature: "", status: "active") }
    out.add("poll", topic: 2, time: stamp+2, question: "Historical aggregate poll", options: %w[North South], counts: [5,3], max_choices: 1)
    out.add("poll_ballot", topic: 2, member: 2, choice: 1)
    out.add("message", id: 1, sender: 2, recipient: 1, body: "Synthetic retained direct mail", read: false, time: stamp+4)
    kinds = %w[moderation warning report revision pending removed]
    kinds.each_with_index do |kind,index|
      field = %w[revision pending removed].include?(kind) ? "body" : "reason"
      post = %w[pending removed].include?(kind) ? 900+index : 3
      table = kind == "revision" ? "post_revisions" : "synthetic_history"
      data = { field => ARCHIVE_WORDS.fetch(index), "original_post" => post }
      data["markup"] = "plain" if field == "body"
      out.add_history({ "kind" => kind, "table" => table, "id" => index+1, "time" => stamp+5,
        "actor" => 2, "member" => 1, "forum" => 2, "topic" => 2, "post" => post,
        "data" => data })
    end
  end
end

def native_counts(db)
  %w[users forums threads posts moderatorlog warnings reportedcontent privatemessages polls rubyboard_history].to_h do |table|
    [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0,0)]
  end
end

# Invoke MyBB's actual search entry point and then its actual result page.
# The native search log SID is a temporary opaque identifier, used without
# printing it. Result permissions are checked again by the real entry point.
def search(db, actor, uid, word, results_dir, mode, found:, topic_id: nil, forum_id: nil)
  token = word.unpack1("H*")
  before = db.query("SELECT sid FROM {prefix}searchlog WHERE uid=#{uid} AND BINARY keywords=CONVERT(X'#{token}' USING utf8mb4)").rows.flatten
  query = "action=do_search&keywords=#{word}&postthread=1&showresults=posts&forums[]=#{forum_id || 'all'}"
  path = results_dir.join("search-#{mode}-#{actor}-#{word}-#{forum_id || 'all'}.html")
  html = app_request(actor,"search.php",query,output: path)
  after = db.query("SELECT sid,threads,posts FROM {prefix}searchlog WHERE uid=#{uid} AND BINARY keywords=CONVERT(X'#{token}' USING utf8mb4)").rows.reject { |row| before.include?(row.first) }
  if found
    assert(after.size == 1, "Native #{mode} search did not return expected #{actor} result")
    sid, tids, pids = after.first
    assert(tids.split(",").map(&:to_i).include?(topic_id) && !pids.empty?, "Native #{mode} search matched wrong discussion")
    result = app_request(actor,"search.php","action=results&sid=#{sid}",output: results_dir.join("results-#{mode}-#{actor}-#{word}-#{forum_id || 'all'}.html"))
    expected_title = word == PUBLIC_WORD ? PUBLIC_TITLE : STAFF_TITLE
    assert(result.include?(expected_title), "Native #{mode} result page omitted the expected discussion")
    assert(ARCHIVE_WORDS.none? { |archive_word| result.include?(archive_word) }, "Protected text reached native search results")
    sid
  else
    assert(after.empty? && html.match?(/no results were returned|do not have permission|invalid search/i), "Native #{mode} search returned unauthorized or archived content for #{actor}")
    assert(!html.include?(STAFF_TITLE), "Native denied search exposed restricted thread title")
    nil
  end
end

connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection,PREFIX)
assert(!db.table_names.include?("rubyboard_history"), "Fixture history table exists; use a fresh installed prefix")
assert(db.query("SELECT username FROM {prefix}users").rows.flatten == [ADMIN], "Use a fresh synthetic install with exactly the fixture administrator")

Dir.mktmpdir("mybb-application") do |temporary|
  root = Pathname.new(temporary).realpath
  if ENV["RESULT_DIR"]
    results = Pathname.new(ENV.fetch("RESULT_DIR")).realpath
    assert(results.directory? && results.stat.owned? && (results.stat.mode & 0o077).zero? && results.children.empty?, "Use an empty private result directory")
    assert(!results.to_s.start_with?(APP.to_s+"/"), "Put test output outside the native app root")
  else
    results = root.join("results").tap { |directory| directory.mkdir(0o700) }
  end
  input, returned = %w[input returned].map { |name| root.join(name).tap { |directory| directory.mkdir(0o700) } }
  key, wrong_key = %w[history-key wrong-key].map { |name| root.join(name).tap { |path| BoardMove::HistoryCipher.generate(path) } }
  receipt = root.join("receipt.jsonl")
  ENV["HISTORY_KEY_FILE"] = key.to_s
  ENV["MEDIA_ROOT"] = APP.to_s
  # Confirm PHP really points at the selected native clone before moving data.
  app_request(ADMIN,"index.php",output: results.join("fresh-index.html"))
  # Convert this one explicitly supplied installed fixture prefix to
  # transactional tables only after the actual PHP config check.
  db.table_names.each do |table|
    engine = db.query("SELECT ENGINE FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.dig(0,0)
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB") unless engine == "InnoDB"
  end
  build_package(input)
  assert(ARCHIVE_WORDS.none? { |word| input.join("records.jsonl").read.include?(word) || input.join("discussions.jsonl").read.include?(word) }, "Protected input contains plaintext history")
  bridge("prepare-history",key,key: key)
  initial = native_counts(db)
  review = bridge("write",input,key: key).first
  digest = review[/APPLY=([0-9a-f]{64})/,1] or raise "Missing native review digest"
  assert(native_counts(db) == initial, "Native rehearsal changed the fixture")
  bridge("write",input,key: key,apply: digest,receipt: receipt)
  records = receipt.readlines.map { |line| JSON.parse(line) }
  maps = %w[member forum topic post].to_h do |kind|
    [kind, records.filter_map { |row| [row["source"],row["destination"]] if row["kind"] == kind }.to_h]
  end
  members, forums, topics, posts = maps.values_at("member","forum","topic","post")
  assert(members.size == 2 && forums.size == 2 && topics.size == 2 && posts.size == 4, "Incomplete native receipt")
  counts = native_counts(db)
  assert(counts["rubyboard_history"] == initial["rubyboard_history"] + 7 && counts["posts"] == initial["posts"] + 4, "Protected history or discussion count changed")
  %w[moderatorlog warnings reportedcontent].each { |table| assert(counts[table] == initial[table], "Historical evidence appeared in active native #{table}") }
  assert(db.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.none? { |entry| ARCHIVE_WORDS.any? { |word| entry.include?(word) } }, "Native history contains plaintext")
  kinds = JSON.parse(bridge("check-history",key,key: key).first).fetch("history")
  assert(kinds == %w[mail_deadline moderation pending removed report revision warning].to_h { |kind| [kind,1] }, "Incorrect protected archive kinds")
  bridge("check-history",wrong_key,key: wrong_key,expect_success: false)

  # Native counts first rebuild while the imported tree is still held. Forum
  # count flags must already support the source's approved-post semantics.
  assert(app_request(ADMIN,"rebuild",output: results.join("held-rebuild.txt")).include?("REBUILD_READY"), "Native rebuild did not finish")
  held_user_counts = db.query("SELECT uid,postnum,threadnum FROM {prefix}users WHERE uid IN (#{members.values.join(',')}) ORDER BY uid").rows
  assert(held_user_counts.map { |row| row.drop(1) } == [[2,1],[2,1]], "Held imported user counters lost on native recount")
  flags = db.query("SELECT usepostcounts,usethreadcounts FROM {prefix}forums WHERE fid IN (#{forums.values.join(',')})").rows
  assert(flags == [[1,1],[1,1]], "Imported discussions lack the native count flags")
  ["guest",USERS[0],ADMIN].each do |actor|
    denied_page(app_request(actor,"showthread.php","tid=#{topics.fetch(2)}",output: results.join("held-thread-#{actor}.html")),STAFF_WORD,STAFF_TITLE)
  end
  denied_page(app_request("guest","showthread.php","tid=#{topics.fetch(1)}",output: results.join("held-public-thread.html")),PUBLIC_WORD,PUBLIC_TITLE)
  assert(!app_request("guest","index.php",output: results.join("held-index.html")).include?(STAFF_TITLE), "Held topic visible on guest index")

  # Explicitly review this synthetic fixture's identities, category and
  # branch ACLs. The importer itself must have installed every hold above.
  category = db.query("SELECT pid FROM {prefix}forums WHERE fid=#{forums.fetch(1)}").rows.dig(0,0)
  assert(category && category.positive?, "Imported category missing")
  db.update("users","uid",members.fetch(1),usergroup: 2,displaygroup: 0,receivepms: 1)
  db.update("users","uid",members.fetch(2),usergroup: 4,displaygroup: 0,receivepms: 1)
  [category,*forums.values].each do |forum|
    db.update("forums","fid",forum,active: 1,open: 0,password: "")
  end
  [category,forums.fetch(1)].each do |forum|
    db.query("UPDATE {prefix}forumpermissions SET canview=1,canviewthreads=1,cansearch=1 WHERE fid=#{forum} AND gid IN (1,2,4)")
  end
  db.query("UPDATE {prefix}forumpermissions SET canview=1,canviewthreads=1,cansearch=1 WHERE fid=#{forums.fetch(2)} AND gid=4")
  db.query("UPDATE {prefix}settings SET value='0' WHERE name='searchfloodtime'")
  db.query("UPDATE {prefix}settings SET value='1' WHERE name='hideprivateforums'")
  db.query("UPDATE {prefix}settings SET value='standard' WHERE name='searchtype'")
  assert(app_request(ADMIN,"rebuild",output: results.join("reviewed-rebuild.txt")).include?("REBUILD_READY"), "Reviewed native rebuild did not finish")
  forum_counts = db.query("SELECT fid,threads,posts,unapprovedposts,deletedposts FROM {prefix}forums WHERE fid IN (#{forums.values.join(',')}) ORDER BY fid").rows
  assert(forum_counts.map { |row| row.drop(1) } == [[1,2,0,0],[1,2,0,0]], "Rebuilt forum counters include hidden history or miss approved posts")
  topic_counts = db.query("SELECT tid,replies,unapprovedposts,deletedposts FROM {prefix}threads WHERE tid IN (#{topics.values.join(',')}) ORDER BY tid").rows
  assert(topic_counts.map { |row| row.drop(1) } == [[1,0,0],[1,0,0]], "Rebuilt thread counters changed")
  user_counts = db.query("SELECT uid,postnum,threadnum,totalpms,unreadpms FROM {prefix}users WHERE uid IN (#{members.values.join(',')})").rows.to_h { |uid,*row| [uid,row] }
  assert(user_counts == {members.fetch(1)=>[2,1,1,1],members.fetch(2)=>[2,1,1,0]}, "Reviewed stock user/PM recount diverged from retained content")
  poll = db.query("SELECT numvotes,votes,closed FROM {prefix}polls WHERE tid=#{topics.fetch(2)}").rows.first
  assert(poll == [8,"5||~|~||3",1], "Archived aggregate poll changed after native counter rebuild")
  %w[moderatorlog warnings reportedcontent].each { |table| assert(native_counts(db)[table] == initial[table], "Rebuild replayed protected history into native #{table}") }

  ["guest",USERS[0]].each do |actor|
    index = app_request(actor,"index.php",output: results.join("reviewed-index-#{actor}.html"))
    assert(!index.include?(STAFF_TITLE), "Restricted title leaked on native index")
    public_page = app_request(actor,"showthread.php","tid=#{topics.fetch(1)}",output: results.join("public-thread-#{actor}.html"))
    assert(public_page.include?(PUBLIC_WORD) && public_page.include?("Public reply"), "Reviewed public discussion failed to load")
    denied_page(app_request(actor,"showthread.php","tid=#{topics.fetch(2)}",output: results.join("restricted-thread-#{actor}.html")),STAFF_WORD,STAFF_TITLE)
    denied_page(app_request(actor,"forumdisplay.php","fid=#{forums.fetch(2)}",output: results.join("restricted-forum-#{actor}.html")),STAFF_WORD,STAFF_TITLE)
  end
  staff_page = app_request(USERS[1],"showthread.php","tid=#{topics.fetch(2)}",output: results.join("staff-thread.html"))
  assert(staff_page.include?(STAFF_WORD) && staff_page.include?("Restricted reply") && staff_page.include?("Historical aggregate poll"), "Reviewed staff discussion or historical poll failed to load")
  logs = app_request(USERS[1],"modcp.php","action=modlogs",output: results.join("staff-native-modlogs.html"))
  assert(logs.include?("Moderator Logs") && logs.include?("there were no results found"), "Native staff log surface was inaccessible or populated")
  reports = app_request(USERS[1],"modcp.php","action=reports",output: results.join("staff-native-reports.html"))
  assert(reports.include?("Report Center") && reports.include?("currently no unread reports"), "Native report surface was inaccessible or populated")

  modes = ["standard"]
  fulltext = app_request(ADMIN,"fulltext",output: results.join("native-index-rebuild.txt"))
  assert(fulltext.include?("FULLTEXT_READY") || fulltext.include?("FULLTEXT_UNAVAILABLE"), "Native fulltext rebuild returned unexpected output")
  if fulltext.include?("FULLTEXT_READY")
    # Exercise both native modes separately, with the installed indexes.
    modes << "fulltext"
    db.query("UPDATE {prefix}settings SET value='standard' WHERE name='searchtype'")
    app_request(ADMIN,"rebuild",output: results.join("standard-settings.html"))
  end
  modes.each do |mode|
    if mode == "fulltext"
      db.query("UPDATE {prefix}settings SET value='fulltext' WHERE name='searchtype'")
      app_request(ADMIN,"rebuild",output: results.join("fulltext-settings.html"))
    end
    [ ["guest",0], [USERS[0],members.fetch(1)] ].each do |actor,uid|
      search(db,actor,uid,PUBLIC_WORD,results,mode,found: true,topic_id: topics.fetch(1))
      search(db,actor,uid,STAFF_WORD,results,mode,found: false,forum_id: forums.fetch(2))
      search(db,actor,uid,STAFF_WORD,results,mode,found: false)
      search(db,actor,uid,ARCHIVE_WORDS[3],results,mode,found: false)
    end
    staff_sid = search(db,USERS[1],members.fetch(2),STAFF_WORD,results,mode,found: true,topic_id: topics.fetch(2))
    search(db,USERS[1],members.fetch(2),ARCHIVE_WORDS[3],results,mode,found: false)
    stolen = app_request("guest","search.php","action=results&sid=#{staff_sid}",output: results.join("staff-search-sid-guest-#{mode}.html"))
    assert(!stolen.include?(STAFF_TITLE) && !stolen.include?(STAFF_WORD), "Guest replay of staff search results leaked protected content")
  end
  bridge("read",returned,key: key)
  returned_rows = []
  BoardMove::Package.new(returned).each { |row| returned_rows << row.fetch("record") if row["type"] == "history" && row.fetch("record")["engine"] == "rubyboard" }
  assert(returned_rows.size == 6 && ARCHIVE_WORDS.all? { |word| returned_rows.any? { |row| row["data"].values.include?(word) } }, "Protected history lost or altered after native PHP application use")
  assert(ARCHIVE_WORDS.none? { |word| returned.join("records.jsonl").read.include?(word) || returned.join("discussions.jsonl").read.include?(word) }, "Protected history leaked in return package")
  assert(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows.dig(0,0) == 8,"Native PHP altered protected archive")
  puts "MyBB installed native application passed hold, permission review, recount, closed poll, #{modes.join(' and ')} search, sealed history and readback checks."
end
connection.close
