#!/usr/bin/env ruby
# Run only on a synthetic, socket-only lab. Creates and drops its own database.
# DISPOSABLE_TEST=yes DB_SOCKET=... DB_USER=... ruby test/ops/native_community_history.rb
require "tmpdir"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/community_history"

def check(valid, note)
  raise note unless valid
end

STAMP = 1_700_000_000
CANARY = "private-ü-<tag> &amp;".freeze
LINKS = { "member" => Set[12], "actor" => Set[14], "forum" => Set[16],
  "topic" => Set[18], "post" => Set[20] }.freeze

# Independent expected native values. These include stale account references
# and markup, both of which must remain inert in the sealed source evidence.
def mybb
  {
    "announcements" => [
      { aid: 1, fid: 16, uid: 14, subject: CANARY, message: "Body\r\n" + CANARY,
        startdate: STAMP, enddate: 0, allowhtml: 1, allowmycode: 0, allowsmilies: 1 },
      { aid: 3, fid: -1, uid: 999, subject: "Global", message: "x" * 65_535,
        startdate: STAMP, enddate: STAMP + 10, allowhtml: 0, allowmycode: 1, allowsmilies: 0 }
    ],
    "reputation" => [
      { rid: 6, uid: 12, adduid: 14, pid: 20, reputation: -2, dateline: STAMP, comments: CANARY }
    ],
    "threadratings" => [{ rid: 7, tid: 18, uid: 12, rating: 4 }],
    "threadprefixes" => [
      { pid: 8, prefix: "Release", displaystyle: CANARY, forums: "16,17", groups: "-1" }
    ],
    "threads" => [{ tid: 18, fid: 16, prefix: 8, numratings: 1, totalratings: 4, notes: CANARY }],
    "forums" => [
      { fid: 16, name: "One", description: CANARY, linkto: "", type: "f", pid: 0, disporder: 1,
        active: 1, open: 0, allowhtml: 1, allowmycode: 0, allowsmilies: 0, allowimgcode: 1,
        allowvideocode: 0, allowpicons: 1, allowtratings: 1, usepostcounts: 1, usethreadcounts: 0,
        requireprefix: 1, showinjump: 0, style: 2, overridestyle: 1, defaultdatecut: 7,
        defaultsortby: "lastpost", defaultsortorder: "desc" }
    ],
    "polls" => [{ pid: 11, tid: 18, dateline: STAMP, timeout: 7, closed: 1, multiple: 1, public: 1, maxoptions: 2 }],
    "badwords" => [{ bid: 5, badword: "foo.*", replacement: CANARY, regex: 1 }],
    "mycode" => [{ cid: 27, title: "Rule", description: CANARY, regex: "(a)", replacement: "$1", active: 1, parseorder: 5 }],
    "groupleaders" => [{ lid: 7, gid: 2, uid: 12, canmanagemembers: 1, canmanagerequests: 0, caninvitemembers: 1 }],
    "joinrequests" => [{ rid: 14, uid: 12, gid: 8, reason: CANARY, dateline: STAMP, invite: 1 }]
  }
end

def smf(engine)
  request = { id_request: 4, id_member: 12, id_group: 5, time_applied: STAMP, reason: CANARY }
  tables = { "log_group_requests" => [request],
    "group_moderators" => [{ id_group: 5, id_member: 12 }, { id_group: 6, id_member: 12 }],
    "categories" => [{ id_cat: 9, name: "Group", cat_order: 2, can_collapse: 1 }],
    "boards" => [{ id_board: 16, name: "One", description: CANARY, id_cat: 9, id_parent: 0,
      child_level: 0, board_order: 1, count_posts: 1, id_theme: 2, override_theme: 1, redirect: "" }],
    "topics" => [{ id_topic: 18, id_board: 16, id_poll: 8, id_previous_board: 0, id_previous_topic: 0, locked: 1 }],
    "polls" => [{ id_poll: 8, voting_locked: 1, max_votes: 2, expire_time: 0, hide_results: 2,
      change_vote: 1, id_member: 12, guest_vote: 0, reset_poll: 0, poster_name: CANARY }] }
  if engine == "smf21"
    request.merge!(status: 2, id_member_acted: 14, member_name_acted: CANARY,
      time_acted: STAMP + 1, act_reason: "In review")
    # Cross the first page within one content type, then the next page
    # between two types on the same content ID.
    tables["mentions"] = { "msg" => 129, "quote" => 127, "topic" => 1 }.flat_map do |type, count|
      ((1...count).to_a << 999).map do |id|
        { content_id: 20, content_type: type, id_mentioned: id, id_member: 14, time: STAMP }
      end
    end
    tables["topics"].first.merge!(redirect_expires: 0, id_redirect_topic: 0)
  end
  tables
end

def phpbb
  { "words" => (1..257).map { |i| { word_id: 2 * i, word: "phrase*#{i}", replacement: CANARY } },
    "disallow" => [{ disallow_id: 2, disallow_username: "reserved%name" }],
    "bbcodes" => [{ bbcode_id: 19, bbcode_tag: "mark", bbcode_helpline: "Hint", display_on_posting: 1,
      bbcode_match: "[mark]{TEXT}[/mark]", bbcode_tpl: CANARY }],
    "forums" => [{ forum_id: 16, forum_name: "One", forum_desc: CANARY, forum_desc_uid: "abcdefgh", forum_flags: 3 }],
    "topics" => [{ topic_id: 18, forum_id: 16, topic_time: STAMP, topic_bumped: 1, poll_length: 0 }] }
end

def settings(engine)
  if engine == "mybb18"
    {
      "attachtypes" => [{ atid: 20, name: "Text", mimetype: "text/plain", extension: "txt", maxsize: 1024 }],
      "adminoptions" => [{ uid: -4, notes: CANARY }, { uid: 0, notes: "" }, { uid: 12, notes: "Later" }],
      "adminviews" => [{ vid: 15, uid: 12, title: CANARY, type: "user", fields: "active", perpage: 15 }],
      "modtools" => [{ tid: 16, name: "Tool", description: CANARY, type: "t", threadoptions: "close" }],
      "questions" => [{ qid: 17, question: "First?", active: 1 }],
      "warninglevels" => [{ lid: 19, percentage: 80, action: "hold" }],
      "warningtypes" => [{ tid: 13, title: "Late", points: 2, expirationtime: 10 }],
      "promotions" => [{ pid: 18, title: CANARY, description: "Club", enabled: 1, posts: 10 }],
      "templategroups" => [{ gid: 33, prefix: "old", title: CANARY, isdefault: 1 }],
      "templatesets" => [{ sid: 14, title: "Backup" }],
      "templates" => (1..257).map { |id| { tid: id, title: "Template #{id}", template: CANARY, sid: -2, dateline: STAMP } },
      "themes" => [{ tid: 17, name: CANARY, pid: 1, def: 1, properties: "red" }],
      "themestylesheets" => [{ sid: 31, name: "Styles", tid: 17, stylesheet: "body {color: red}" }]
    }
  elsif engine.start_with?("smf")
    { "subscriptions" => [{ id_subscribe: 32, name: "Supporters", description: CANARY, cost: "1.25", length: "2M",
      id_group: 57, add_groups: "1,3", active: 0, repeatable: 1, allow_partial: 1, reminder: 4, email_complete: "Thanks!" }] }
  else
    {
      "teampage" => [{ teampage_id: 7, group_id: 8, teampage_name: CANARY, teampage_position: 2, teampage_parent: 0 }],
      "extension_groups" => [{ group_id: 8, group_name: "Posters", cat_id: 1, download_mode: 1, max_filesize: 8192 }],
      "extensions" => [{ extension_id: 11, group_id: 8, extension: "jpg" }]
    }
  end
end

# Build deliberately reduced schemas without using an application's data.
# Forbidden stock columns and arbitrary extensions must never enter history.
def populate(db, tables)
  tables.each do |table, rows|
    extra = { plugin_field: "must-not-travel" }
    extra.merge!(authsecret: "omit", recovery_codes: "omit", permissions: "omit") if table == "adminoptions"
    extra[:answer] = "omit" if table == "questions"
    extra[:password] = "native-only" if table == "forums"
    extra[:forum_password] = "native-only" if table == "forums"
    extra[:ipaddress] = "192.0.2.1" if table == "threadratings"
    columns = rows.first.merge(extra).map do |name, value|
      type = value.is_a?(Integer) ? "BIGINT" : "TEXT"
      type = "VARCHAR(10)" if name == :content_type
      "`#{name}` #{type} NOT NULL"
    end
    db.query("CREATE TABLE {prefix}#{table} (#{columns.join(',')}) ENGINE=InnoDB")
    rows.reverse_each { |row| db.insert(table, row.merge(extra)) }
  end
end

def rejects(pattern)
  yield
  raise "An invalid transfer was accepted"
rescue BoardMove::Invalid => error
  raise unless pattern.match?(error.message)
end

def capture(db, engine, root, option:, key:, configuration: nil)
  ENV["PRESERVE_CONFIGURATION"] = configuration
  ENV["PRESERVE_COMMUNITY"] = option
  ENV["HISTORY_KEY_FILE"] = key
  path = Dir.mktmpdir("package", root)
  tables = nil
  db.snapshot do
    BoardMove::Package.new(path).write(engine) do |package|
      BoardTransfer.new_file(package.discussions) do |file|
        out = BoardTransfer::Writer.new(file, engine)
        out.add("forum", id: 16, name: "One")
        out.finish
      end
      tables = BoardMove::CommunityHistory.new(db, engine).export(package, links: LINKS)
    end
  end
  check(!File.read(File.join(path, "records.jsonl")).include?(CANARY), "Raw text escaped the encrypted section")
  history = []
  BoardMove::Package.new(path).each do |item|
    check(item["type"] == "history", "Unexpected active record")
    history << item.fetch("record")
  end
  [tables, history]
end

def verify(engine, expected, tables, history)
  check(tables.sort == expected.keys.sort, "Inventory mismatch")
  check(history.map { |r| r["origin"] }.uniq.size == 1, "Mixed origins")
  groups = history.group_by { |row| row.fetch("table") }
  check(groups.keys.sort == tables.sort, "Unexpected table")
  expected.each do |table, rows|
    records = groups.fetch(table)
    check(records.size == rows.size, "Wrong #{table} row count")
    rows.each_with_index do |fields, index|
      record = records.fetch(index)
      id = %w[group_moderators mentions adminoptions].include?(table) ? index + 1 : fields.values.first
      check(record["engine"] == engine && record["id"] == id, "Wrong #{table} identity")
      check(record["data"] == fields.transform_keys(&:to_s), "Changed #{table} fields or order")
      expected_links = record["original"].select { |role, n| LINKS.fetch(role).include?(n) }
      check(expected_links == record.slice(*LINKS.keys), "Stale #{table} links")
    end
  end
  if groups["adminoptions"]
    check(groups["adminoptions"].map { |r| r["original"] } == [{}, {}, { "member" => 12 }], "Nonmember admin IDs linked")
  elsif engine == "mybb18"
    check(groups["reputation"].first["original"] == { "actor" => 14, "member" => 12, "post" => 20 }, "Reputation identity")
    check(groups["announcements"].last["original"] == { "actor" => 999 }, "Global announcement references")
    check(groups["threadratings"].first["original"] == { "member" => 12, "topic" => 18 }, "Rating identity")
  elsif engine == "smf21" && groups["mentions"]
    check(groups["mentions"].last["original"] == { "member" => 999, "actor" => 14 }, "Mention identity")
  end
  first = history.first
  rejects(/community/i) { BoardMove::HistoryRecord.validate!(first.merge("data" => first["data"].merge("plugin_field" => "x"))) }
end

abort "Use a synthetic socket-only lab" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Networking must be disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_community_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("community") do |root|
    key = File.join(root, "history.key")
    BoardMove::HistoryCipher.generate(key)
    BoardMove::ENGINES.each do |engine|
      db = BoardTransfer::Database.new(conn, "#{engine}_")
      tables = case engine
      when "mybb18" then mybb
      when /^smf/ then smf(engine)
      else phpbb
      end
      config = settings(engine)
      populate(db, tables.merge(config))
      check(capture(db, engine, root, option: nil, key: key) == [[], []], "Enabled by default")
      check(capture(db, engine, root, option: "no", key: nil) == [[], []], "Opt out ignored")
      rejects(/HISTORY_KEY_FILE/) { capture(db, engine, root, option: "yes", key: nil) }
      captured, history = capture(db, engine, root, option: "yes", key: key)
      verify(engine, tables, captured, history)
      rejects(/HISTORY_KEY_FILE/) { capture(db, engine, root, option: nil, configuration: "yes", key: nil) }
      selected, extra = capture(db, engine, root, option: nil, configuration: "yes", key: key)
      verify(engine, config, selected, extra)
      combined, both = capture(db, engine, root, option: "yes", configuration: "yes", key: key)
      verify(engine, tables.merge(config), combined, both)
      if engine == "smf21"
        # A duplicate compound key straddling a cursor would skip one row.
        # A damaged schema must fail the count check instead of claiming success.
        db.insert("mentions", tables.fetch("mentions").fetch(127).merge(plugin_field: "other"))
        rejects(/incomplete community/i) { capture(db, engine, root, option: "yes", key: key) }
      end
      # A populated table missing a required field cannot be counted as covered.
      table, fields = tables.first
      db.query("ALTER TABLE {prefix}#{table} DROP COLUMN `#{fields.first.keys.first}`")
      rejects(/columns/) { capture(db, engine, root, option: "yes", key: key) }
      puts "#{engine} OK, #{combined.size} tables, #{both.size} sealed records including #{extra.size} configuration entries"
    end
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
