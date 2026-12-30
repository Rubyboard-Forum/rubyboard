#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_fixture TEMPLATE_PREFIX=qa123 ruby test/ops/native_alert_history.rb
require "tmpdir"
require "trilogy"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/inventory"
%w[native_preferences native_access_source native_access_target native_accounts native_tree native_media native_source native_target].each do |part|
  require_relative "../../lib/board_move/#{part}"
end

def check(ok, message)
  raise message unless ok
end

# Only clone schema and installed group and permission catalogs into a new database.
def fixture(db, template, prefix, engine)
  names = db.query("SELECT table_name FROM information_schema.tables WHERE table_schema='#{template}' AND table_type='BASE TABLE'").rows.flatten
  names.grep(/\A#{prefix}/).each do |name|
    table = name.delete_prefix(prefix)
    next if table.start_with?("rubyboard_")
    check(/\A[a-zA-Z0-9_]+\z/.match?(table), "Unexpected schema name")
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{name}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  case engine
  when /phpbb/
    db.query("INSERT INTO {prefix}groups SELECT * FROM #{template}.#{prefix}groups WHERE group_name IN ('GUESTS','REGISTERED','ADMINISTRATORS')")
    db.query("INSERT INTO {prefix}acl_options SELECT * FROM #{template}.#{prefix}acl_options")
    db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
  when "mybb18"
    db.query("INSERT INTO {prefix}usergroups SELECT * FROM #{template}.#{prefix}usergroups WHERE gid<=7")
  end
  BoardMove::NativeHistoryStore.new(db, engine, BoardMove::HistoryCipher.load!).prepare!
end

def to_native(root, db, engine, snapshots, history: [])
  dir = Dir.mktmpdir("to-native", root)
  BoardMove::Package.new(dir).write("rubyboard") do |pkg|
    BoardTransfer.new_file(pkg.discussions) do |file|
      out = BoardTransfer::Writer.new(file, "rubyboard")
      out.add("forum", id: 2, name: "Polls")
      snapshots.each_with_index do |_, index|
        id = index + 1
        out.add("topic", id: id, title: "Question #{id}", pinned: false, locked: false)
        out.add("post", id: id, author: 1, name: "Writer", time: 1_512_345_671, body: "Discuss the results")
      end
      out.finish
    end
    pkg.add("section", id: 1, name: "Fixture", position: 1)
    pkg.add("branch", id: 2, section: 1, parent: 0, position: 1, description: "", access: "staff")
    %w[Writer Reader].each_with_index do |name, index|
      pkg.add("member", id: index + 1, name: name, status: "active", time: 1_500_000_000)
    end
    snapshots.each_with_index do |fields, index|
      next unless fields
      topic = index + 1
      pkg.add("poll", **fields, topic: topic, time: 1_512_345_678)
      pkg.add("poll_ballot", topic: topic, member: 2, choice: 1)
    end
    history.each { |record| pkg.add_history(record, preserved: true) }
  end
  trial = BoardMove::NativeTarget.new(db, engine)
  trial.write(dir)
  check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows == [[1]], "History did not roll back")
  BoardMove::NativeTarget.new(db, engine).tap { |writer| writer.write(dir, apply: trial.approval) }
end

def read_package(root, db, engine)
  dir = Dir.mktmpdir("return", root)
  BoardMove::NativeSource.new(db, engine).read(dir)
  records = Hash.new { |hash, key| hash[key] = [] }
  BoardMove::Package.new(dir).each { |row| records[row["type"]] << row }
  records
end

def hidden(records)
  records["history"].map { |r| r["record"] }.select { |r| BoardMove::HiddenSmfPoll::KINDS.include?(r["kind"]) }
end

def large_poll(engine)
  result = { question: "Original choices", options: %w[Yes No], counts: [3, 0], guest_voters: 2, max_choices: 1 }
  case engine
  when /phpbb/
    result.merge(options: (1..128).map { |i| "Choice #{i}" }, counts: [3] + Array.new(127, 0))
  when /smf/
    result.merge(options: ["Large label " + ("café" * 75), "No"], counts: [70_000, 0])
  else
    result.merge(question: "A" * 240)
  end
end

def replace_voter(db, engine, id)
  case engine
  when /phpbb/ then db.update("users", "user_id", id, user_regdate: 1_700_000_000)
  when /smf/ then db.update("members", "id_member", id, date_registered: 1_700_000_000)
  else db.update("users", "uid", id, regdate: 1_700_000_000)
  end
end

def edit_opening(db, engine, id)
  case engine
  when /phpbb/ then db.update("posts", "post_id", id, post_text: "Changed")
  when /smf/ then db.update("messages", "id_msg", id, body: "Changed")
  else db.update("posts", "pid", id, message: "Changed")
  end
end

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic templates on a local socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Networking must be disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_polls_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("protected-polls") do |root|
    key = File.join(root, "history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key
    earlier = []
    profiles.sort_by { |engine, _| engine == "smf21" ? 0 : 1 }.each do |engine, suffix|
      db = BoardTransfer::Database.new(conn, "p_#{suffix}_")
      fixture(db, template, "#{base}#{suffix}_", engine)
      db = BoardTransfer::Database.new(conn, "p_#{suffix}_")
      large = large_poll(engine)
      normal = { question: "Club colour", options: %w[Red Green], counts: [1, 0], max_choices: 1 }
      source = earlier
      moved = to_native(root, db, engine, [large, normal], history: source)
      topic = moved.topics.fetch(1)
      reader = moved.accounts.ids.fetch(2)
      check(moved.issues.any? { |i| i["kind"] == "poll" && i["reason"].include?("protected history") }, "Missing retention issue")
      first = read_package(root, db, engine)
      check(hidden(first) == source, "Confidential vote lost on return")
      check(first["poll"].size == 2, "Unrecoverable oversized poll")
      poll = first["poll"].find { |r| r["topic"] == topic }
      check(poll && large.all? { |field, value| poll[field.to_s] == value } && poll["time"] == 1_512_345_678, "Snapshot drift")
      check(first["poll_ballot"].any? { |r| r["member"] == reader && r["topic"] == topic && r["choice"] == 1 }, "Missing vote")
      if engine.start_with?("smf")
        active = moved.topics.fetch(2)
        pid = db.query("SELECT id_poll FROM {prefix}topics WHERE id_topic=#{active}").rows.dig(0, 0)
        db.update("polls", "id_poll", pid, hide_results: 2)
        ordinary = read_package(root, db, engine)
        check(hidden(ordinary) == source && ordinary["poll"].size == 1, "Exposed hidden poll")
        ENV["PRESERVE_HIDDEN_POLLS"] = "yes"
        captured = read_package(root, db, engine)
        ENV.delete("PRESERVE_HIDDEN_POLLS")
        check(captured["poll"].size == 1 && captured["poll_ballot"].size == 1, "Released withheld results")
        records = hidden(captured) - source
        check(records.size == 4, "Expected confidential header, two choices and one ballot")
        check(records.first.dig("data", "hide_results") == 2 && records.first.dig("data", "question") == "Club colour", "Header drift")
        check(records.last.dig("data", "id_member") == reader, "Voter drift")
        earlier = records
      end
      # A replacement can be incomplete. Never use a protected snapshot to
      # overwrite a new poll, even if the native choices are still empty.
      table, key, column = case engine
      when /phpbb/ then %w[topics topic_id poll_start]
      when /smf/ then %w[topics id_topic id_poll]
      else %w[threads tid poll]
      end
      db.update(table, key, topic, column.to_sym => 999_999)
      check(read_package(root, db, engine)["poll"].none? { |r| r["topic"] == topic }, "Poll returned over replacement")
      db.update(table, key, topic, column.to_sym => 0)
      replace_voter(db, engine, reader)
      changed = read_package(root, db, engine)
      check(changed["poll_ballot"].none? { |r| r["topic"] == topic }, "Reassigned vote")
      check(changed["poll"].any? { |r| r["topic"] == topic && r["counts"] == large[:counts] }, "Lost original counts")
      edit_opening(db, engine, moved.posts.fetch(1))
      check(read_package(root, db, engine)["poll"].none? { |r| r["topic"] == topic }, "Recovered on edited topic")
      puts "#{engine} returned exact oversized poll. Replacement, changed voter and edited topic checked. #{source.size} private rows carried."
    end
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
