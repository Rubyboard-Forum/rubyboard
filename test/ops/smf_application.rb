#!/usr/bin/env ruby
# Synthetic private move into a newly installed, disposable SMF 2.1.8 board.
require "json"
require "open3"
require "pathname"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

abort "Set DISPOSABLE_TEST=yes for a newly installed local clone" unless ENV["DISPOSABLE_TEST"] == "yes"
abort "Use a dedicated nonempty table prefix" unless /\A[a-zA-Z0-9_]{1,40}\z/.match?(ENV.fetch("PREFIX"))
phase, location = ARGV
root = Pathname.new(location.to_s)
abort "Use a private, absolute scratch directory outside the web root" unless root.absolute? && root.realpath == root && root.directory? && (root.stat.mode & 0o077).zero?
if ENV["MEDIA_ROOT"]
  media = Pathname.new(ENV.fetch("MEDIA_ROOT")).realpath
  abort "Keep the protected fixture outside native media and the application tree" if root == media || root.to_s.start_with?(media.to_s + "/")
end
key = root.join("keys", "history")
ENV["HISTORY_KEY_FILE"] = key.to_s
ENV["OFFLINE_COPY"] = "yes"
command = File.expand_path("../../bin/forum-move", __dir__)


def check(value, message)
  raise message unless value
end

def move(command, action, path, apply: nil, receipt: nil, reject: nil)
  output, error, status = Open3.capture3({ "APPLY" => apply, "RECEIPT" => receipt&.to_s }, command, action, "smf21", path.to_s)
  if reject
    check(!status.success? && error.include?(reject), "Expected rejected move")
  else
    check(status.success?, "Native move failed: #{error}")
  end
  output
end

# Distinct terms used by the web and offline assertions. They must never
# appear in native public or private thread/search results.
HISTORY = {
  "moderation" => ["moderation_events", { "reason" => "zebraverdict archived moderation reason" }],
  "warning" => ["warnings", { "reason" => "cobaltwarning archived warning" }],
  "report" => ["reports", { "report_text" => "quartzreport archived report" }],
  "report_note" => ["report_events", { "staff_note" => "violetnote archived staff note" }],
  "revision" => ["post_revisions", { "body" => "saffronrevision protected prior text", "markup" => "plain" }],
  "removed" => ["posts", { "post_text" => "onyxremoved protected removed body" }],
  "pending" => ["posts", { "post_text" => "emberpending protected pending body" }]
}.freeze

connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))
check(db.query("SELECT value FROM {prefix}settings WHERE variable='smfVersion'").rows == [["2.1.8"]], "Expected stock SMF 2.1.8")
check(db.query("SELECT COUNT(*) FROM {prefix}members WHERE member_name='LabAdministrator' AND id_group=1").rows == [[1]], "Expected dedicated synthetic administrator")
check(db.query("SELECT COUNT(*) FROM {prefix}members WHERE member_name='LabReader' AND id_group=0").rows == [[1]], "Expected dedicated synthetic reader")

begin
  if phase == "import"
    check(root.children.empty?, "Expected an empty private scratch directory")
    check(db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[2]], "Expected only the two synthetic users in the installed copy")
    check(db.query("SELECT COUNT(*) FROM {prefix}topics").rows == [[1]], "Expected only the installer welcome topic")
    check(!db.table_names.include?("rubyboard_history"), "Choose a fresh installed prefix with no history table")
    root.join("keys").mkdir(0o700)
    BoardMove::HistoryCipher.generate(key)
    input = root.join("package")
    input.mkdir(0o700)
    stamp = Time.now.to_i - 60
    package = BoardMove::Package.new(input)
    package.write("rubyboard") do |writer|
      BoardTransfer.new_file(package.discussions) do |out|
        records = BoardTransfer::Writer.new(out, "rubyboard")
        records.add("forum", id: 1, name: "Lab public forum")
        records.add("topic", id: 1, title: "Lab public traversal", pinned: false, locked: false)
        records.add("post", id: 1, author: 1, name: "ArchiveReader", time: stamp, body: "Amberlattice public café & <sample>")
        records.add("post", id: 2, author: 2, name: "ArchiveModerator", time: stamp + 1, body: "Second public fixture reply")
        records.add("post", id: 3, author: 3, name: "ArchiveAuthor", time: stamp + 2, body: "Third fixture reply paginatecheck")
        records.add("topic", id: 2, title: "Lab locked discussion", pinned: true, locked: true)
        records.add("post", id: 4, author: 1, name: "ArchiveReader", time: stamp, body: "Goldenlock fixture locked post")
        records.add("forum", id: 2, name: "Lab staff space")
        records.add("topic", id: 3, title: "Lab confidential discussion", pinned: false, locked: false)
        records.add("post", id: 5, author: 2, name: "ArchiveModerator", time: stamp, body: "Indigolocker confidential café & field notes")
        records.add("post", id: 6, author: 3, name: "ArchiveAuthor", time: stamp + 1, body: "Staff-only followup secretpassage")
        records.finish
      end
      writer.add("section", id: 1, name: "Lab migrated section", position: 1)
      writer.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "Public lab discussion", access: "inherit")
      writer.add("branch", id: 2, section: 1, parent: 0, position: 2, description: "Staff-only lab discussion", access: "staff")
      %w[ArchiveReader ArchiveModerator ArchiveAuthor].each_with_index do |name, index|
        writer.add("member", id: index + 1, name: name, time: stamp, signature: "", email: "#{name.downcase}@example.invalid", status: "active")
      end
      HISTORY.each_with_index do |(kind, (table, data)), index|
        writer.add_history({ "kind" => kind, "table" => table, "id" => index + 1, "time" => stamp,
          "data" => data, "actor" => 2, "member" => 3, "forum" => 2, "topic" => 3, "post" => 5 })
      end
    end
    move(command, "prepare-history", key)
    trial = move(command, "write", input)
    digest = trial[/APPLY=([0-9a-f]{64})/, 1] or raise "Missing reviewed approval"
    move(command, "write", input, apply: "wrong", reject: "changed")
    check(JSON.parse(move(command, "check-history", key))["history"].empty?, "Rolled-back history remained")
    check(db.query("SELECT COUNT(*) FROM {prefix}boards WHERE name LIKE 'Lab %'").rows == [[0]], "Rolled-back forums remained")
    receipt = root.join("receipt.jsonl")
    move(command, "write", input, apply: digest, receipt: receipt)
    move(command, "write", input, apply: digest, reject: "already moved")
    check(JSON.parse(move(command, "check-history", key))["history"] == HISTORY.keys.to_h { |kind| [kind, 1] }, "History count mismatch")
    rows = receipt.readlines.map { |line| JSON.parse(line) }
    check(rows.last["complete"], "Receipt incomplete")
    map = rows.filter_map { |row| [row["kind"], row["source"], row["destination"]] if row.key?("kind") }.group_by(&:first).transform_values do |entries|
      entries.to_h { |_, source, destination| [source, destination] }
    end
    check(map.transform_values(&:size) == { "member" => 3, "forum" => 2, "topic" => 3, "post" => 6 }, "Unexpected native mapping")
    BoardTransfer.new_file(root.join("ids.json")) { |file| file.puts JSON.generate(map) }
    history_seals = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
    BoardTransfer.new_file(root.join("history.digest")) { |file| file.puts Digest::SHA256.hexdigest(JSON.generate(history_seals)) }
    check(HISTORY.values.none? { |_, data| history_seals.to_s.include?(data.values.first) }, "Plaintext in protected history storage")
    puts "Private move: reviewed rollback and approved commit, 2 forums, 3 topics, 6 posts, 3 inactive accounts, 7 independently protected records"
  elsif phase == "verify"
    map = JSON.parse(root.join("ids.json").read)
    history_seals = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
    check(Digest::SHA256.hexdigest(JSON.generate(history_seals)) == root.join("history.digest").read.strip, "Native application altered protected storage")
    check(JSON.parse(move(command, "check-history", key))["history"] == HISTORY.keys.to_h { |kind| [kind, 1] }, "Application altered history counts")
    output = Pathname.new(Dir.mktmpdir("returned-", root.to_s))
    move(command, "read", output)
    records = []
    BoardMove::Package.new(output).each { |row| records << row }
    protected = records.filter_map { |row| row["record"] if row["type"] == "history" && row.dig("record", "engine") == "rubyboard" }
    check(protected.size == HISTORY.size, "Returned archive incomplete")
    protected.each do |row|
      table, data = HISTORY.fetch(row["kind"])
      check(row["table"] == table && row["data"] == data, "Historical content changed")
      check(row["actor"] == map.dig("member", "2") && row["member"] == map.dig("member", "3") &&
        row["forum"] == map.dig("forum", "2") && row["topic"] == map.dig("topic", "3") && row["post"] == map.dig("post", "5"), "Historical attribution changed")
    end
    check(HISTORY.values.none? { |_, data| output.join("records.jsonl").read.include?(data.values.first) || output.join("discussions.jsonl").read.include?(data.values.first) }, "Protected text leaked to returned plaintext")
    check(db.query("SELECT COUNT(*) FROM {prefix}log_reported").rows == [[0]] && db.query("SELECT COUNT(*) FROM {prefix}log_reported_comments").rows == [[0]] &&
      db.query("SELECT COUNT(*) FROM {prefix}log_comments WHERE comment_type='warning'").rows == [[0]], "Protected evidence entered native staff queues")
    settings = db.query("SELECT variable, value FROM {prefix}settings").rows.to_h
    check(settings.fetch("totalMessages").to_i == db.query("SELECT COUNT(*) FROM {prefix}messages WHERE approved=1").rows.dig(0, 0), "Global post recount incorrect")
    check(settings.fetch("totalTopics").to_i == db.query("SELECT COUNT(*) FROM {prefix}topics WHERE approved=1").rows.dig(0, 0), "Global topic recount incorrect")
    check(settings.fetch("maxMsgID").to_i == db.query("SELECT MAX(id_msg) FROM {prefix}messages").rows.dig(0, 0), "Global max message ID incorrect")
    check(settings.fetch("totalMembers").to_i == db.query("SELECT COUNT(*) FROM {prefix}members WHERE is_activated=1").rows.dig(0, 0), "Global active member recount incorrect")
    check(settings["search_index"] == "custom", "Native custom index was not selected")
    map.fetch("forum").each do |source, id|
      actual = db.query("SELECT num_posts,num_topics,member_groups FROM {prefix}boards WHERE id_board=#{id.to_i}").rows.fetch(0)
      expected_counts = source == "1" ? [4, 2] : [2, 1]
      expected_groups = source == "1" ? %w[-1 0] : []
      check(actual.first(2) == expected_counts && actual[2].split(",").sort == expected_groups, "Native forum count or access changed")
    end
    map.fetch("member").values.each do |id|
      check(db.query("SELECT posts,is_activated FROM {prefix}members WHERE id_member=#{id.to_i}").rows == [[2, 10]], "Native imported author count or inactive status changed")
    end
    map.fetch("topic").values.each do |id|
      check(db.query("SELECT COUNT(*) FROM {prefix}log_search_subjects WHERE id_topic=#{id.to_i}").rows.dig(0, 0).positive?, "Native subject index is missing a topic")
      counts = db.query("SELECT t.num_replies, COUNT(m.id_msg)-1 FROM {prefix}topics t JOIN {prefix}messages m ON t.id_topic=m.id_topic AND m.approved=1 WHERE t.id_topic=#{id.to_i} GROUP BY t.num_replies").rows
      check(counts.size == 1 && counts.first[0] == counts.first[1], "Native reply count incorrect")
    end
    map.fetch("post").values.each do |id|
      check(db.query("SELECT COUNT(*) FROM {prefix}log_search_words WHERE id_msg=#{id.to_i}").rows.dig(0, 0).positive?, "Native body index is missing a post")
    end
    puts "Native maintenance: global/member/topic counters, subject cache and custom body index verified"
    posts = []
    BoardTransfer::Reader.new(output.join("discussions.jsonl")).each do |row|
      posts << row if row["type"] == "post" && map.fetch("post").values.include?(row["id"])
    end
    check(posts.size == 6, "Returned current posts missing")
    puts "Offline return: six original current posts, seven exact opaque history seals, original attribution and empty native report/warning queues"
  else
    abort "Usage: smf_application.rb import|verify /private/scratch"
  end
ensure
  connection.close
end
