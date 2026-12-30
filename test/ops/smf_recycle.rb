#!/usr/bin/env ruby
# Commits synthetic discussion/recycle fixtures to a fresh disposable native
# SMF installer database. Both public-text and private-move CLIs read that copy.
require "tmpdir"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

abort "Set DISPOSABLE_TEST=yes for a fresh test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Use smf20 or smf21" unless %w[smf20 smf21].include?(engine)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"),
  username: ENV.fetch("DB_USER"), password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX", "smf_"))
db.require_transactional!(%w[categories boards topics messages members settings])


def command(name, engine, file, env = {})
  path = File.expand_path("../../bin/#{name}", __dir__)
  out, err, status = Open3.capture3({ "OFFLINE_COPY" => "yes", "HISTORY_KEY_FILE" => nil, "FORUMS" => nil }.merge(env), path, "read", engine, file.to_s)
  raise err unless status.success?
  out
end

def discussions(path)
  records = []
  BoardTransfer::Reader.new(path).each { |row| records << row }
  records
end

def check_discussions(path, normal, withheld, recycle)
  rows = discussions(path)
  ids = rows.select { |row| row["type"] == "post" }.map { |row| row["id"] }
  raise "Ordinary published discussion missing" unless (normal - ids).empty?
  raise "Removed or hidden post leaked to discussion export" unless (withheld & ids).empty?
  raise "Recycle board hierarchy omitted" unless rows.any? { |row| row["type"] == "forum" && row["id"] == recycle }
end

def setting(db, key, value)
  db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('#{key}','#{Integer(value)}') ON DUPLICATE KEY UPDATE value=VALUES(value)")
end

def thread(db, board, member, body, topic_fields = {}, post_fields = {})
  topic = db.insert("topics", id_board: board, **topic_fields)
  post = db.insert("messages", id_board: board, id_topic: topic, id_member: member, poster_name: "RecycleFixture",
    poster_time: Time.now.to_i - 60, subject: "Synthetic recycle fixture", body: body, **post_fields)
  db.update("topics", "id_topic", topic, id_first_msg: post, id_last_msg: post)
  [topic, post]
end

begin
  raise "Use an unmodified disposable board without recycle fixtures" if db.query("SELECT id_member FROM {prefix}members WHERE member_name='RecycleFixture'").rows.any?
  fixture = db.snapshot(write: true, commit: true) do
    required = engine == "smf20" ? { message_labels: "", openid_uri: "" } : {}
    member = db.insert("members", member_name: "RecycleFixture", real_name: "RecycleFixture", email_address: "recyclefixture@example.invalid",
      date_registered: 1, is_activated: 10, passwd: "synthetic", buddy_list: "", signature: "", ignore_boards: "", **required)
    category_fields = engine == "smf21" ? { description: "" } : {}
    category = db.insert("categories", name: "Recycle test fixtures", **category_fields)
    boards = %w[Discussion SyntheticRecycle OtherDiscussion].map do |name|
      db.insert("boards", id_cat: category, name: name, description: "", member_groups: "")
    end
    main, recycle, other = boards
    normal_topic, normal_post = thread(db, main, member, "Published main synthetic text")
    # A restored topic outside the recycle bin may retain an old-board ID.
    _, other_post = thread(db, other, member, "Published independent synthetic text", { id_previous_board: main })
    _, pending = thread(db, main, member, "SMF_RECYCLE_TEST_PENDING", { approved: 0 }, { approved: 0 })
    _, removed = thread(db, recycle, member, "SMF_RECYCLE_TEST_WHOLE", { id_previous_board: main })
    _, reply = thread(db, recycle, member, "SMF_RECYCLE_TEST_REPLY", { id_previous_topic: normal_topic }, { icon: "recycled" })
    _, unknown = thread(db, recycle, member, "SMF_RECYCLE_TEST_MARKERLESS")
    setting(db, "recycle_board", recycle)
    setting(db, "recycle_enable", 1)
    { member: member, main: main, recycle: recycle, normal_topic: normal_topic, normal: [normal_post, other_post],
      withheld: [pending, removed, reply, unknown], history: { pending => ["pending", "SMF_RECYCLE_TEST_PENDING"],
        removed => ["removed", "SMF_RECYCLE_TEST_WHOLE"], reply => ["removed", "SMF_RECYCLE_TEST_REPLY"] } }
  end

  Dir.mktmpdir("smf-recycle") do |dir|
    root = Pathname.new(dir).realpath
    key_dir = root.join("key").tap { |path| path.mkdir(0o700) }
    key = key_dir.join("history.key")
    BoardMove::HistoryCipher.generate(key)
    original_env = ENV["HISTORY_KEY_FILE"]
    begin
      [1, 0].each do |enabled|
        setting(db, "recycle_enable", enabled)
        ordinary = root.join("ordinary-#{enabled}.jsonl")
        command("forum-bridge", engine, ordinary, "HISTORY_KEY_FILE" => key.to_s)
        check_discussions(ordinary, fixture.fetch(:normal), fixture.fetch(:withheld), fixture.fetch(:recycle))
        raise "Secret body in ordinary text" if ordinary.read.include?("SMF_RECYCLE_TEST_")
        selected = root.join("selected-#{enabled}.jsonl")
        command("forum-bridge", engine, selected, "FORUMS" => fixture.fetch(:recycle).to_s)
        raise "Explicit recycle forum selection bypassed hold" if discussions(selected).any? { |row| %w[topic post].include?(row["type"]) }

        no_key = root.join("no-key-#{enabled}").tap { |path| path.mkdir(0o700) }
        command("forum-move", engine, no_key)
        check_discussions(no_key.join("discussions.jsonl"), fixture.fetch(:normal), fixture.fetch(:withheld), fixture.fetch(:recycle))
        metadata = no_key.join("records.jsonl").read
        raise "Restricted body without history key" if metadata.include?("SMF_RECYCLE_TEST_")
        ENV.delete("HISTORY_KEY_FILE")
        no_key_rows = []
        BoardMove::Package.new(no_key).each { |row| no_key_rows << row }
        raise "Unexpected unprotected history" if no_key_rows.any? { |row| row["type"] == "history" }
        %w[pending removed].each do |kind|
          raise "Missing #{kind} omission issue" unless no_key_rows.any? { |row| row["type"] == "issue" && row["kind"] == "history" && row["reason"].include?("#{kind} records omitted") }
        end

        protected = root.join("protected-#{enabled}").tap { |path| path.mkdir(0o700) }
        command("forum-move", engine, protected, "HISTORY_KEY_FILE" => key.to_s)
        check_discussions(protected.join("discussions.jsonl"), fixture.fetch(:normal), fixture.fetch(:withheld), fixture.fetch(:recycle))
        raise "Protected records contain plaintext" if protected.join("records.jsonl").read.include?("SMF_RECYCLE_TEST_")
        rejected = false
        begin
          BoardMove::Package.new(protected).each { |_| }
        rescue BoardMove::Invalid
          rejected = true
        end
        raise "Protected history opened without its key" unless rejected
        ENV["HISTORY_KEY_FILE"] = key.to_s
        history = []
        BoardMove::Package.new(protected).each { |row| history << row.fetch("record") if row["type"] == "history" }
        fixture.fetch(:history).each do |id, (kind, body)|
          record = history.find { |entry| entry["table"] == "messages" && entry["id"] == id }
          raise "Missing exact protected history for #{id}" unless record && record["kind"] == kind && record["data"]["body"] == body &&
            record["original"]["post"] == id && record["member"] == fixture.fetch(:member) && !record.key?("post")
          if body.end_with?("REPLY")
            raise "Prior topic link lost" unless record["topic"] == fixture.fetch(:normal_topic)
          elsif body.end_with?("WHOLE")
            raise "Prior forum link lost" unless record["forum"] == fixture.fetch(:main)
          end
        end
        raise "Markerless recycle row classified as deleted" if history.any? { |row| row.dig("data", "body") == "SMF_RECYCLE_TEST_MARKERLESS" }
        raise "Published post incorrectly in restricted history" if history.any? { |row| row["table"] == "messages" && fixture.fetch(:normal).include?(row["id"]) }
        puts "#{engine}, recycle_enable=#{enabled}: ordinary and explicit forum reads held; private move preserved only marked history encrypted, unrelated posts published"
      end
    ensure
      original_env ? ENV["HISTORY_KEY_FILE"] = original_env : ENV.delete("HISTORY_KEY_FILE")
    end
  end
ensure
  connection.close
end
