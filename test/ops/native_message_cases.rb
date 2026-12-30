#!/usr/bin/env ruby
# Runs against an isolated, socket-only MariaDB instance with invented rows.
require "tmpdir"
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/history_review"
require_relative "../../lib/board_move/history_comparison"

def check(condition, message)
  raise message unless condition
end

def source_tables(db, engine)
  snapshot = engine == "phpbb30" ? "" : ",reported_post_text MEDIUMTEXT,reported_post_uid VARCHAR(8),reported_post_bitfield VARCHAR(255),
    reported_post_enable_bbcode TINYINT DEFAULT 1,reported_post_enable_smilies TINYINT DEFAULT 1,reported_post_enable_magic_url TINYINT DEFAULT 0"
  db.query(<<~SQL)
    CREATE TABLE {prefix}reports (report_id INT UNSIGNED PRIMARY KEY, post_id INT UNSIGNED DEFAULT 0,
      pm_id INT UNSIGNED, report_time INT UNSIGNED DEFAULT 1660000456, user_id INT DEFAULT 3,
      user_notify TINYINT DEFAULT 0, report_closed TINYINT DEFAULT 0, report_text MEDIUMTEXT,
      reason_id INT DEFAULT 7 #{snapshot}, KEY(pm_id)) ENGINE=InnoDB
  SQL
  db.query("CREATE TABLE {prefix}reports_reasons (reason_id INT PRIMARY KEY, reason_title TEXT, reason_description TEXT) ENGINE=InnoDB")
  db.query(<<~SQL)
    CREATE TABLE {prefix}privmsgs (msg_id INT PRIMARY KEY, author_id INT DEFAULT 2, message_reported TINYINT,
      message_time INT DEFAULT 1650000000, message_text TEXT, author_ip VARCHAR(40) DEFAULT '192.0.2.1',
      bcc_address TEXT, to_address TEXT, message_subject TEXT) ENGINE=InnoDB
  SQL
end

def capture(db, engine, root, flag)
  ENV["PRESERVE_MESSAGE_REPORTS"] = flag
  path = Dir.mktmpdir("out-", root)
  issues = []
  db.snapshot do
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 2, name: "Club")
        writer.finish
      end
      empty = Set.new
      BoardMove::NativeHistory.new(db, engine, out).export(members: empty, forums: empty, topics: empty, posts: empty,
        issue: ->(*args) { issues << args })
    end
  end
  check(!File.read(File.join(path, "records.jsonl")).include?("Confidential"), "Plaintext in archive")
  rows = []
  BoardMove::Package.new(path).each { |item| rows << item["record"] if item["type"] == "history" }
  [path, rows, issues]
end

abort "Use disposable local SQL" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_message_cases_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("message-cases-") do |root|
    key = ENV["HISTORY_KEY_FILE"] = File.join(root, "history.key")
    BoardMove::HistoryCipher.generate(key)
    BoardMove::MessageCases::PHPBB.each_with_index do |engine, i|
      prefix = "cases#{i}_"
      db = BoardTransfer::Database.new(conn, prefix)
      source_tables(db, engine)
      db.insert("reports_reasons", reason_id: 7, reason_title: "Confidential heading", reason_description: "Original reason")
      [7, 8, 9].each do |id|
        db.insert("privmsgs", msg_id: id, message_reported: id == 9 ? 0 : 1,
          message_text: "unrelated current text", bcc_address: "hidden address", message_subject: "private title")
      end
      snapshot = engine == "phpbb30" ? {} : { reported_post_text: "Confidential original ü", reported_post_uid: "sample" }
      52.times do |index|
        db.insert("reports", snapshot.merge(report_id: index + 1, pm_id: index == 0 ? 7 : 9,
          report_text: "Confidential report #{index}", report_closed: index == 0 ? 0 : 1))
      end
      db.insert("reports", report_id: 75, pm_id: 71, report_text: "Confidential lost letter", reason_id: 8)
      db.insert("reports", report_id: 77, pm_id: 99, post_id: 3, report_text: "mixed reference")
      db = BoardTransfer::Database.new(conn, prefix)
      check(capture(db, engine, root, "no")[1].empty?, "Capture requires selection")
      path, rows, issues = capture(db, engine, root, "yes")
      check(rows.size == 54 && rows.last["kind"] == BoardMove::MessageCases::FLAG && rows.last["id"] == 8, "Flags or reports changed")
      first = rows.first["data"]
      check(first["message_reported"] == 1 && first["reason_title"] == "Confidential heading" && first["author_id"] == 2, "Missing context")
      check(first["reported_post_text"] == snapshot[:reported_post_text], "Snapshot substitution")
      check(rows.none? { |r| r["id"] == 77 || !r["original"].empty? }, "Case references changed")
      check(issues.size == 2 && !issues.inspect.include?("Confidential"), "Missing or sensitive warnings")
      check(!JSON.generate(rows).match?(/192\.0\.2|current text|hidden address|private title|mixed reference/), "Unrelated content copied")
      index = File.join(root, "index#{i}")
      check(BoardMove::CaseReview.write(path, index) == {"open"=>2, "closed"=>51, "unmatched_flag"=>1}, "Case states differ")
      check(!File.read(index).include?("Confidential"), "Content in case index")
      ordinary = File.join(root, "review#{i}")
      BoardMove::HistoryReview.write(path, ordinary)
      check(File.empty?(ordinary), "Case in general history")
      selection = File.join(root, "private#{i}")
      ref = JSON.parse(File.foreach(index).first).fetch("reference")
      BoardMove::CaseReview.write(path, selection, selection: ref)
      check(JSON.parse(File.read(selection)) == rows.first, "Single case extraction changed")
      BoardMove::ENGINES.each_with_index do |target, j|
        tag = "return#{i}#{j}_"
        dest = BoardTransfer::Database.new(conn, tag)
        users = target.start_with?("smf") ? "members" : "users"
        dest.query("CREATE TABLE {prefix}#{users} (id INT PRIMARY KEY) ENGINE=InnoDB")
        source_tables(dest, target) if target.start_with?("phpbb")
        cipher = BoardMove::HistoryCipher.load!(key)
        BoardMove::NativeHistoryStore.new(dest, target, cipher).prepare!
        dest = BoardTransfer::Database.new(conn, tag)
        [false, true].each do |commit|
          dest.snapshot(write: true, commit: commit) do
            writer = BoardMove::NativeHistory.new(dest, target, BoardMove::Package.new(path))
            writer.prepare
            rows.each do |row|
              writer.write(row, accounts: Struct.new(:ids).new({}), forums: {}, topics: {}, posts: {}, issue: ->(*) { raise "Unexpected issue" })
            end
            writer.finish
          end
          check(BoardMove::NativeHistoryStore.new(dest, target, cipher).read.count.zero?, "Rollback failed") unless commit
        end
        after, returned, = capture(dest, target, root, "no")
        check(returned == rows && BoardMove::HistoryComparison.compare(path, after)[:ok], "Private cases changed")
        if target.start_with?("phpbb")
          check(dest.query("SELECT COUNT(*) FROM {prefix}reports").rows == [[0]], "Report reactivated")
          check(dest.query("SELECT COUNT(*) FROM {prefix}privmsgs").rows == [[0]], "Delivered a deleted letter")
        end
      end
      puts "#{engine} checked 54 records on seven profiles, including selection, orphan flags, missing letters, sealed recovery and rollback"
    end
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
