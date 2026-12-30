#!/usr/bin/env ruby
# Synthetic private move into a newly installed, disposable phpBB 3.3 board.
require "json"
require "open3"
require "pathname"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history_store"

abort "Set DISPOSABLE_TEST=yes for a newly installed local clone" unless ENV["DISPOSABLE_TEST"] == "yes"
abort "Use a dedicated nonempty table prefix" unless /\A[a-zA-Z0-9_]{1,40}\z/.match?(ENV.fetch("PREFIX"))
phase, location = ARGV
root = Pathname.new(location.to_s)
abort "Use a private, absolute scratch directory outside the web root" unless root.absolute? && root.realpath == root && root.directory? && (root.stat.mode & 0o077).zero?
key = root.join("keys", "history")
ENV["HISTORY_KEY_FILE"] = key.to_s
ENV["OFFLINE_COPY"] = "yes"
command = File.expand_path("../../bin/forum-move", __dir__)


def check(value, message)
  raise message unless value
end

def move(command, action, path, apply: nil, receipt: nil, reject: nil)
  output, error, status = Open3.capture3({ "APPLY" => apply, "RECEIPT" => receipt&.to_s }, command, action, "phpbb33", path.to_s)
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
MEMBERS = %w[LabReader LabModerator LabAuthor].freeze

def check_native_history(connection, key, map, move)
  members = map.fetch("member").to_h { |source, destination| [Integer(source), destination] }
  expected = MEMBERS.each_with_index.to_h do |name, index|
    [members.fetch(index + 1), "#{name.downcase}@example.invalid"]
  end
  counts = HISTORY.keys.to_h { |kind| [kind, 1] }.merge("member_evidence" => expected.size)
  actual = JSON.parse(move.call("check-history", key))["history"]
  check(actual == counts, "Unexpected protected history kinds or counts")
  evidence = {}
  # The import creates the history table after the initial table list was cached.
  fresh_db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))
  store = BoardMove::NativeHistoryStore.new(fresh_db, "phpbb33", BoardMove::HistoryCipher.load!(key))
  store.read do |row|
    next unless row["kind"] == "member_evidence"

    member = row.fetch("member")
    data = row.fetch("data")
    check(!evidence.key?(member) && row["id"] == member && row["original"] == { "member" => member },
      "Duplicate or misattributed member evidence")
    check(data.keys.sort == %w[baseline email] && data["email"] == expected.fetch(member) &&
      /\A[a-f0-9]{64}\z/.match?(data["baseline"].to_s), "Member evidence differs from the fixture")
    evidence[member] = data["email"]
  end
  check(evidence == expected, "Missing member evidence")
end

connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))
check(db.query("SELECT config_value FROM {prefix}config WHERE config_name='sitename'").rows == [["Synthetic native history rehearsal"]], "Expected dedicated synthetic board")
check(db.query("SELECT config_value FROM {prefix}config WHERE config_name='version'").rows.dig(0, 0).start_with?("3.3."), "Expected stock phpBB 3.3")

begin
  if phase == "import"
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
        records.add("post", id: 1, author: 1, name: "LabReader", time: stamp, body: "Amberlattice public café & <sample>")
        records.add("post", id: 2, author: 2, name: "LabModerator", time: stamp + 1, body: "Second public fixture reply")
        records.add("post", id: 3, author: 3, name: "LabAuthor", time: stamp + 2, body: "Third fixture reply paginatecheck")
        records.add("topic", id: 2, title: "Lab locked discussion", pinned: true, locked: true)
        records.add("post", id: 4, author: 1, name: "LabReader", time: stamp, body: "Goldenlock fixture locked post")
        records.add("forum", id: 2, name: "Lab staff space")
        records.add("topic", id: 3, title: "Lab confidential discussion", pinned: false, locked: false)
        records.add("post", id: 5, author: 2, name: "LabModerator", time: stamp, body: "Indigolocker confidential café & field notes")
        records.add("post", id: 6, author: 3, name: "LabAuthor", time: stamp + 1, body: "Staff-only followup secretpassage")
        records.finish
      end
      writer.add("section", id: 1, name: "Lab migrated section", position: 1)
      writer.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "Public lab discussion", access: "inherit")
      writer.add("branch", id: 2, section: 1, parent: 0, position: 2, description: "Staff-only lab discussion", access: "staff")
      MEMBERS.each_with_index do |name, index|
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
    check(db.query("SELECT COUNT(*) FROM {prefix}forums WHERE forum_name LIKE 'Lab %'").rows == [[0]], "Rolled-back forums remained")
    receipt = root.join("receipt.jsonl")
    move(command, "write", input, apply: digest, receipt: receipt)
    move(command, "write", input, apply: digest, reject: "already moved")
    rows = receipt.readlines.map { |line| JSON.parse(line) }
    check(rows.last["complete"], "Receipt incomplete")
    map = rows.filter_map { |row| [row["kind"], row["source"], row["destination"]] if row.key?("kind") }.group_by(&:first).transform_values do |entries|
      entries.to_h { |_, source, destination| [source, destination] }
    end
    check(map.transform_values(&:size) == { "member" => 3, "forum" => 2, "topic" => 3, "post" => 6 }, "Unexpected native mapping")
    check_native_history(connection, key, map, ->(action, path) { move(command, action, path) })
    BoardTransfer.new_file(root.join("ids.json")) { |file| file.puts JSON.generate(map) }
    history_seals = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
    BoardTransfer.new_file(root.join("history.digest")) { |file| file.puts Digest::SHA256.hexdigest(JSON.generate(history_seals)) }
    check(HISTORY.values.none? { |_, data| history_seals.to_s.include?(data.values.first) }, "Plaintext in protected history storage")
    puts "Private move: reviewed rollback and approved commit, 2 forums, 3 topics, 6 posts, 3 inactive accounts, protected history and member evidence verified"
  elsif phase == "verify"
    map = JSON.parse(root.join("ids.json").read)
    history_seals = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
    check(Digest::SHA256.hexdigest(JSON.generate(history_seals)) == root.join("history.digest").read.strip, "Native application altered protected storage")
    check_native_history(connection, key, map, ->(action, path) { move(command, action, path) })
    output = root.join("returned")
    output.mkdir(0o700)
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
    check(db.query("SELECT COUNT(*) FROM {prefix}warnings").rows == [[0]] && db.query("SELECT COUNT(*) FROM {prefix}reports").rows == [[0]], "Protected evidence entered native staff queues")
    posts = []
    BoardTransfer::Reader.new(output.join("discussions.jsonl")).each do |row|
      posts << row if row["type"] == "post"
    end
    check(posts.count { |row| map.fetch("post").values.include?(row["id"]) } == 6, "Returned current posts missing")
    reply = posts.find { |row| row["body"] == "Fixture native reply nativereplycheck" }
    check(reply && reply["author"] == map.dig("member", "1"), "Native application reply omitted or misattributed")
    approval = records.filter_map { |row| row["record"] if row["type"] == "history" }.find do |row|
      row["engine"] == "phpbb33" && row["kind"] == "moderation" && row.dig("data", "log_operation") == "LOG_POST_APPROVED" &&
        row["post"] == reply["id"] && row["actor"] == map.dig("member", "2")
    end
    check(approval, "Native moderator approval missing from protected return")
    puts "Offline return: six original current posts, native approved reply and its staff approval history, seven exact opaque source history seals, original attribution and empty native report/warning queues"
  else
    abort "Usage: phpbb_application.rb import|verify /private/scratch"
  end
ensure
  connection.close
end
