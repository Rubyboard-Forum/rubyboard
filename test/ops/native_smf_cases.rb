#!/usr/bin/env ruby
# Use only a disposable socket-only lab and explicitly selected synthetic
# installed board templates. Creates and drops its own separate database.
require "tmpdir"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/history_comparison"

TEMPLATES = { "phpbb30"=>"p30", "phpbb31"=>"p31", "phpbb32"=>"p32", "phpbb33"=>"phpbb", "mybb18"=>"mybb", "smf20"=>"s20", "smf21"=>"smf" }.freeze
MARK = "Synthetic warning notice: <tag> &amp; lluvia 🌧️".freeze
Cases = BoardMove::SmfCases
Accounts = Struct.new(:ids) do
  def guest?(_) = false
end

def check(value, reason)
  raise reason unless value
end

def rejects(pattern)
  yield
  raise "Expected invalid case record rejection"
rescue BoardMove::Invalid => error
  raise unless pattern.match?(error.message)
end

def clone_profile(conn, template, base, prefix, engine)
  db = BoardTransfer::Database.new(conn, prefix)
  suffix = TEMPLATES.fetch(engine)
  tables = if engine.start_with?("smf")
    %w[members boards topics messages settings]
  elsif engine == "mybb18"
    %w[users forums threads posts]
  else
    %w[users forums topics posts]
  end
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{base}#{suffix}_#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{base}#{suffix}_#{table}")
  end
  if engine.start_with?("smf")
    # Stock layouts (same field widths in every supported 2.x release).
    db.query("CREATE TABLE {prefix}approval_queue (id_msg INT UNSIGNED NOT NULL DEFAULT 0, id_attach INT UNSIGNED NOT NULL DEFAULT 0, id_event SMALLINT UNSIGNED NOT NULL DEFAULT 0) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}log_member_notices (id_notice MEDIUMINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, subject VARCHAR(255) NOT NULL DEFAULT '', body TEXT NOT NULL) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4")
    db.query(<<~SQL)
      CREATE TABLE {prefix}log_comments (
        id_comment MEDIUMINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, id_member MEDIUMINT UNSIGNED NOT NULL DEFAULT 0,
        member_name VARCHAR(80) NOT NULL DEFAULT '', comment_type VARCHAR(8) NOT NULL DEFAULT 'warning',
        id_recipient MEDIUMINT UNSIGNED NOT NULL DEFAULT 0, recipient_name VARCHAR(255) NOT NULL DEFAULT '',
        log_time INT NOT NULL DEFAULT 0, id_notice MEDIUMINT UNSIGNED NOT NULL DEFAULT 0,
        counter TINYINT NOT NULL DEFAULT 0, body TEXT NOT NULL
      ) ENGINE=InnoDB
    SQL
  end
  db
end

def post_ids(db, engine)
  table, id = engine.start_with?("smf") ? %w[messages id_msg] : (engine == "mybb18" ? %w[posts pid] : %w[posts post_id])
  candidates = db.query("SELECT #{id} FROM {prefix}#{table} ORDER BY #{id} LIMIT 30").rows.flatten
  BoardMove::NativePostIdentity.new(db, engine).capture_many(candidates).select { |_, proof| proof }.keys
end

def capture(db, engine, root, flag:, key:, posts:)
  ENV["PRESERVE_SMF_CASES"] = flag
  ENV["HISTORY_KEY_FILE"] = key
  path = Dir.mktmpdir("transfer-", root)
  tables = nil
  issues = []
  db.snapshot do
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 1, name: "One")
        writer.finish
      end
      history = BoardMove::NativeHistory.new(db, engine, out)
      issue = lambda do |kind, id, reason|
        issues << [kind, id, reason]
        out.add("issue", kind: kind, id: id, reason: reason)
      end
      history.export(members: Set.new, forums: Set.new, topics: Set.new, posts: posts.to_set, issue: issue)
      tables = history.smf_case_tables
    end
  end
  check(!File.read(File.join(path, "records.jsonl")).include?(MARK), "Warning notice text appeared outside encrypted history")
  records = []
  BoardMove::Package.new(path).each { |entry| records << entry.fetch("record") if entry["type"] == "history" }
  [tables, records, issues, path]
end

def source_cases(db, post)
  252.times { db.insert("approval_queue", id_msg: post, id_attach: 0, id_event: 0) }
  db.insert("approval_queue", id_msg: 0, id_attach: 0, id_event: 0)
  db.insert("approval_queue", id_msg: post, id_attach: 97, id_event: 0)
  db.insert("approval_queue", id_msg: 0, id_attach: 0, id_event: 65_535)
  db.insert("approval_queue", id_msg: 4_294_967_295, id_attach: 0, id_event: 0)
  # More than one page of distinct triples, including duplicate-free rows.
  251.times { |index| db.insert("approval_queue", id_msg: 0, id_attach: index+1, id_event: 0) }
  db.insert("log_member_notices", id_notice: 1, subject: MARK, body: "Line\r\n[b]historical notice[/b]")
  db.insert("log_member_notices", id_notice: 2, subject: "", body: "x" * 65_535)
  34.times { |index| db.insert("log_member_notices", id_notice: index+3, subject: "Orphan", body: "") }
  db.insert("log_comments", id_member: 1, member_name: "Reviewer", comment_type: "warning", id_recipient: 2,
    recipient_name: "Reader", log_time: 1_608_000_000, id_notice: 1, counter: 1, body: "Original warning reason")
end

template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose disposable synthetic sources and a private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Networking must be disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_smf_cases59_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("smf-cases") do |root|
    key = File.join(root, "history.key")
    BoardMove::HistoryCipher.generate(key)
    originals = %w[smf20 smf21].each_with_index.map do |engine, index|
      source = clone_profile(conn, template, base, "source#{index}_", engine)
      post = post_ids(source, engine).first
      check(post, "Fixture requires a published post")
      source_cases(source, post)
      tables, omitted, _, = capture(source, engine, root, flag: "no", key: key, posts: [post])
      check(tables.empty? && omitted.none? { |r| Cases::KINDS.include?(r["kind"]) }, "Cases captured by default")
      tables, all, issues, path = capture(source, engine, root, flag: "yes", key: key, posts: [post])
      rows = all.select { |r| Cases::KINDS.include?(r["kind"]) }
      queue = rows.select { |r| r["kind"] == Cases::QUEUE }
      notices = rows.select { |r| r["kind"] == Cases::NOTICE }
      check(tables.sort == %w[approval_queue log_member_notices] && queue.size == 507 && notices.size == 36, "Wrong capture counts")
      check(queue.map { |r| r["id"] } == (1..507).to_a, "No-PK queue ordinals changed")
      check(queue.count { |r| r["post"] == post } == 252, "Direct published post links missing or ambiguous links assigned")
      check(queue.any? { |r| r.dig("data", "id_msg") == 4_294_967_295 && !r.key?("post") }, "Orphan reference changed")
      warning = all.find { |r| r["kind"] == "warning" && r.dig("data", "id_notice") == 1 }
      check(warning && warning["origin"] == notices.first["origin"] && notices.first.dig("data", "subject") == MARK, "Warning and notice not reconcilable")
      check(notices[1].dig("data", "body").bytesize == 65_535 && notices.all? { |r| r["original"].empty? }, "Notice text or private refs changed")
      check(issues.none? { |item| item.last.include?(MARK) || item.last.include?("warning notification copy excluded") }, "Notice omission or text disclosure")
      repeated = capture(source, engine, root, flag: "yes", key: key, posts: [post])[1].select { |r| Cases::KINDS.include?(r["kind"]) }
      check(rows.map { |r| r.except("origin") } == repeated.map { |r| r.except("origin") }, "Deterministic source ordering failed")
      check(source.query("SELECT COUNT(*) FROM {prefix}approval_queue").rows == [[507]], "Source queue changed")
      check(source.query("SELECT COUNT(*) FROM {prefix}log_member_notices").rows == [[36]], "Source notices changed")
      bad = queue.first.merge("data" => queue.first["data"].merge("id_event" => -1))
      rejects(/Invalid SMF queue/) { BoardMove::HistoryRecord.validate!(bad) }
      puts "#{engine} captured #{queue.size} queue entries and #{notices.size} notices; warning joins, exact duplicates, missing refs, pagination and opt-in passed"
      [post, rows + [warning]]
    end

    legacy = BoardTransfer::Database.new(conn, "legacy_")
    legacy.query("CREATE TABLE {prefix}log_member_notices (id_notice MEDIUMINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, subject VARCHAR(255) NOT NULL DEFAULT '', body TEXT NOT NULL) ENGINE=InnoDB DEFAULT CHARSET=latin1")
    expanded = "é" * 65_535
    legacy.insert("log_member_notices", id_notice: 1, subject: "Legacy", body: expanded)
    _, decoded, _, = capture(legacy, "smf20", root, flag: "yes", key: key, posts: [])
    check(decoded.find { |r| r["kind"] == Cases::NOTICE }.dig("data", "body") == expanded, "Legacy TEXT encoding expanded or truncated incorrectly")
    puts "Legacy 65535-byte single-byte notice kept its entire decoded UTF-8 body"

    BoardMove::ENGINES.each_with_index do |engine, index|
      db = clone_profile(conn, template, base, "target#{index}_", engine)
      post = post_ids(db, engine).last
      check(post, "Fixture requires a published destination post")
      rows = originals.flat_map(&:last)
      mapping = originals.to_h { |source, _| [source, post] }
      cipher = BoardMove::HistoryCipher.load!(key)
      BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
      db = BoardTransfer::Database.new(conn, "target#{index}_")
      write = lambda do |commit|
        db.snapshot(write: true, commit: commit) do
          history = BoardMove::NativeHistory.new(db, engine, Struct.new(:history_key).new(cipher))
          history.prepare
          rows.each { |row| history.write(row, accounts: Accounts.new({}), forums: {}, topics: {}, posts: mapping, issue: ->(*) {}) }
          history.finish
        end
      end
      rejects(/Duplicate SMF case record/) do
        db.snapshot(write: true) do
          history = BoardMove::NativeHistory.new(db, engine, Struct.new(:history_key).new(cipher))
          history.prepare
          2.times { history.write(rows.first, accounts: Accounts.new({}), forums: {}, topics: {}, posts: mapping, issue: ->(*) {}) }
        end
      end
      write.call(false)
      check(BoardMove::NativeHistoryStore.new(db, engine, cipher).read.count.zero?, "Trial committed cases")
      write.call(true)
      if engine.start_with?("smf")
        %w[approval_queue log_member_notices log_comments].each { |table| check(db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows == [[0]], "Live case records activated") }
      end
      tables, returned, _, = capture(db, engine, root, flag: "no", key: key, posts: [post])
      keys = rows.map { |r| r.values_at("origin", "kind", "id") }.to_set
      returned = returned.select { |r| keys.include?(r.values_at("origin", "kind", "id")) }
      expected = rows.map { |r| r.key?("post") ? r.merge("post" => post) : r }
      check(tables.empty? && returned == expected, "Protected return changed case evidence or links on #{engine}")
      table, id, time = engine.start_with?("smf") ? %w[messages id_msg poster_time] : (engine == "mybb18" ? %w[posts pid dateline] : %w[posts post_id post_time])
      db.update(table, id, post, time => 1)
      _, changed, issues, = capture(db, engine, root, flag: "no", key: key, posts: [post])
      changed = changed.select { |r| keys.include?(r.values_at("origin", "kind", "id")) }
      check(changed == expected.map { |r| r.except("post") } && issues.any? { |item| item.first == Cases::QUEUE }, "Changed post kept an unverified case link")
      puts "#{engine} passed real encrypted return of #{returned.size} records, rollback, and stale-post link removal"
    end
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
