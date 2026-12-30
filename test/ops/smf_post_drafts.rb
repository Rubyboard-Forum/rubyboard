#!/usr/bin/env ruby
# Use a fresh, disposable stock SMF 2.1 installer schema with its welcome
# topic. The synthetic rows and all draft writes are rolled back.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/smf_post_drafts"

abort "Set DISPOSABLE_TEST=yes for a synthetic SMF 2.1 clone" unless ENV["DISPOSABLE_TEST"] == "yes"
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))


def check(value, message)
  raise message unless value
end

begin
  check(db.query("SELECT value FROM {prefix}settings WHERE variable='smfVersion'").rows.dig(0, 0).start_with?("2.1."), "Expected SMF 2.1 schema")
  check(db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]], "Use empty synthetic members")
  check(db.query("SELECT COUNT(*) FROM {prefix}user_drafts").rows == [[0]], "Use empty native drafts")
  db.require_transactional!(%w[members boards user_drafts settings])
  db.snapshot(write: true, commit: false) do
    db.query("UPDATE {prefix}settings SET value='7' WHERE variable='drafts_keep_days'")
    db.query("UPDATE {prefix}settings SET value='1' WHERE variable='drafts_post_enabled'")
    accounts = BoardMove::NativeAccounts.new(db, "smf21", "smf-post-draft-fixture")
    %w[Alice Bob].each_with_index do |member, index|
      accounts.add({ "id" => index + 1, "name" => member, "time" => Time.now.to_i - 60 })
    end
    alice, bob = accounts.ids.values_at(1, 2)
    board, topic = db.query("SELECT id_board,id_topic FROM {prefix}topics ORDER BY id_topic LIMIT 1").rows.fetch(0)
    other = db.insert("boards", id_cat: 1, name: "Fixture private board", description: "", member_groups: "")
    stamp = Time.now.to_i - 300
    adjacent = %w[personal_messages pm_recipients log_notify log_search_subjects log_actions user_alerts messages topics] & db.table_names
    counts = -> { adjacent.to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0)] } }
    initial = counts.call
    counters = -> { db.query("SELECT id_board,num_posts,num_topics,id_last_msg FROM {prefix}boards ORDER BY id_board").rows }
    initial_counters = counters.call
    issues = []
    report = ->(kind, id, reason) { issues << [kind, id, reason] }
    adapter = BoardMove::SmfPostDrafts.new(db, "smf21")
    row = { "id" => 701, "member" => alice, "forum" => other, "topic" => 0, "time" => stamp,
      "subject" => "Café & cameras", "body" => "Private [b]draft[/b] & <proof>\nPath \\notes", "markup" => "bbcode" }
    first = adapter.write(row, issue: report)
    check(first.is_a?(Integer) && first.positive?, "Native newtopic draft did not return its ID")
    stored = db.query("SELECT id_member,id_board,id_topic,type,subject,body,locked,is_sticky FROM {prefix}user_drafts WHERE id_draft=#{first}").rows.first
    check(stored == [alice, other, 0, 0, "Café &amp; cameras", "Private [b]draft[/b] &amp; &lt;proof&gt;<br>Path \\\\notes", 0, 0], "Native draft storage changed")
    reply = row.merge("id" => 702, "forum" => board, "topic" => topic, "subject" => "", "body" => "Reply draft")
    reply_id = adapter.write(reply, issue: report)
    check(reply_id && reply_id != first, "Reply draft missing")
    competing = adapter.write(row.merge("id" => 703, "body" => "Second version"), issue: report)
    check(competing && competing != first, "Competing draft was collapsed")
    subject_only = adapter.write(row.merge("id" => 704, "member" => bob, "subject" => "Subject only", "body" => ""), issue: report)
    check(subject_only, "Subject-only draft was omitted")
    plain = adapter.write(row.merge("id" => 705, "body" => "A [camera] literal", "markup" => "plain"), issue: report)
    markdown = adapter.write(row.merge("id" => 706, "body" => "# Heading\nA [camera](https://example.invalid)", "markup" => "markdown"), issue: report)
    check(plain && markdown && issues.any? { |kind, id, reason| kind == "draft" && id == 706 && reason.include?("Markdown") }, "Plain/Markdown draft handling changed")
    poll = adapter.write(row.merge("id" => 707, "question" => "When?", "options" => "Now\nLater", "days" => "7"), issue: report)
    check(poll && issues.any? { |kind, id, reason| kind == "draft" && id == 707 && reason.include?("poll") }, "Unsupported poll fields not reviewed")
    earlier = adapter.write(row.merge("id" => 708, "expires_at" => stamp + 3600), issue: report)
    check(earlier && issues.any? { |kind, id, reason| kind == "draft" && id == 708 && reason.include?("retention differs") }, "Native deadline mismatch not reviewed")

    unsupported = {
      709 => { "body" => "[b]literal[/b]", "markup" => "plain" },
      710 => { "body" => "[attach id=9]" },
      711 => { "body" => "[member=7]Name[/member]" },
      712 => { "body" => "[html]unsafe[/html]" },
      713 => { "body" => "Literal </textarea> markup" },
      714 => { "body" => "Literal &lt;br&gt; entity" },
      715 => { "subject" => "x" * 101 },
      716 => { "body" => "<" * 20_000 },
      717 => { "forum" => other, "topic" => topic },
      718 => { "member" => 9_000_000 },
      719 => { "time" => stamp - 9 * 86_400 },
      720 => { "time" => stamp + 86_400 },
      721 => { "expires_at" => stamp + 1 },
      722 => { "body" => "Literal &lt camera" },
      723 => { "body" => "Literal &#48 camera" },
      724 => { "body" => "\nLeading line" },
      725 => { "body" => "Literal <br> markup" },
      726 => { "subject" => "0" },
      727 => { "body" => "0" },
      728 => { "body" => "[x] Stock list token", "markup" => "plain" }
    }
    unsupported.each do |id, change|
      check(!adapter.write(row.merge("id" => id, **change), issue: report), "Unsafe or unrepresentable native forum draft accepted")
      check(issues.any? { |kind, source, _| kind == "draft" && source == id }, "Missing forum draft omission issue")
    end

    seed = { id_member: alice, type: 0, id_board: board, id_topic: topic, poster_time: stamp, subject: "Native fixture", body: "Editable &amp; source" }
    flagged = db.insert("user_drafts", **seed.merge(locked: 1, is_sticky: 1, smileys_enabled: 0, icon: "exclamation"))
    mismatch = db.insert("user_drafts", **seed.merge(id_board: other))
    expired = db.insert("user_drafts", **seed.merge(poster_time: stamp - 8 * 86_400))
    foreign = db.insert("user_drafts", **seed.merge(id_member: 9_000_000))
    pm = db.insert("user_drafts", **seed.merge(type: 1))
    rows = []
    adapter.read(members: accounts.ids.values, forums: [board, other], topics: [topic], issue: report) { |draft| rows << draft }
    indexed = rows.to_h { |draft| [draft["id"], draft] }
    check(indexed.fetch(first) == row.merge("id" => first, "expires_at" => stamp + 7 * 86_400), "Newtopic raw draft or native expiry changed")
    check(indexed.fetch(reply_id) == reply.merge("id" => reply_id, "expires_at" => stamp + 7 * 86_400), "Reply destination or text changed")
    check(indexed.fetch(competing)["body"] == "Second version" && indexed.fetch(subject_only)["body"] == "", "Competing or partial draft changed")
    check(indexed.fetch(plain).values_at("body", "markup") == ["A [camera] literal", "bbcode"], "Plain draft lost text")
    check(indexed.fetch(markdown).values_at("body", "markup") == ["# Heading\nA [camera](https://example.invalid)", "bbcode"], "Markdown draft lost text")
    check(indexed.fetch(flagged)["body"] == "Editable & source" && issues.any? { |kind, id, reason| kind == "draft" && id == flagged && reason.include?("moderator flags") }, "Native draft presentation flags not reviewed")
    check([mismatch, expired, foreign, pm].none? { |id| indexed.key?(id) }, "Invalid, inaccessible or PM draft exported")
    [mismatch, expired, foreign].each { |id| check(issues.any? { |kind, source, _| kind == "draft" && source == id }, "Missing source omission issue") }
    restricted = []
    adapter.read(members: [alice], forums: [board], topics: [topic], issue: ->(*) {}) { |draft| restricted << draft }
    check(restricted.map { |draft| draft["id"] }.sort == [reply_id, flagged].sort, "Excluded owner or board was exported")
    check(issues.none? { |_, _, reason| reason.match?(/Café|Private \[b\]|9_000_000|Literal <\/textarea/) }, "Issue disclosed draft content")
    check(counts.call == initial && counters.call == initial_counters, "Draft created live posts, messages, notifications or counters")
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}user_drafts").rows == [[0]], "Rolled-back draft left native rows")
  check(db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]], "Fixture left accounts")
  puts "SMF 2.1 stock forum drafts: new/reply, competing drafts, private owners, text/BBCode, retention, unsupported metadata, zero live data changes and rollback passed"
ensure
  connection.close
end
