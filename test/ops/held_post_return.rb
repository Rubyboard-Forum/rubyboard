#!/usr/bin/env ruby
# Use the synthetic forum_move fixture containing the four published
# posts (including a guest). Clone only the native schemas and rows to
# a fresh PREFIX and use a separate in-process history key. Every archive
# and mutation rolls back; the scratch tables are removed.
# DISPOSABLE_TEST=yes PREFIX=rb_held_return_ TEMPLATE_PREFIX=qa228smf_ \
#   ruby test/ops/held_post_return.rb smf21
require "trilogy"
require "set"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_post_file_archive"

abort "Choose a disposable synthetic native discussion fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Choose an unused scratch prefix" unless db.table_names.empty?

def check(value, error)
  raise error unless value
end

# The real authenticated native history store supplies records. Keep the
# header and payload passes distinct, just as a forum-move read does.
class HeldFileRecords
  attr_reader :payload_reads

  def initialize(db, engine, cipher)
    @db, @engine, @cipher = db, engine, cipher
    @payload_reads = 0
  end

  def register(reader)
    BoardMove::NativeHistoryStore.new(@db, @engine, @cipher).read do |row|
      reader.register(row) if row["kind"] == BoardMove::ProtectedPostFile::HEAD
    end
  end

  def post_files
    @payload_reads += 1
    Enumerator.new do |out|
      BoardMove::NativeHistoryStore.new(@db, @engine, @cipher).read do |row|
        out << row if [BoardMove::ProtectedPostFile::HEAD, BoardMove::ProtectedPostFile::PART].include?(row["kind"])
      end
    end
  end
end

class HeldFileRows
  attr_reader :result

  def initialize = @result = []

  def image(kind, bytes, **fields)
    raise "Unexpected exported public image or unsupported file" unless kind == "attachment"
    @result << [fields, bytes]
  end
end

smf = engine.start_with?("smf")
phpbb = engine.start_with?("phpbb")
post_table, post_key, post_topic, post_board, post_author, body, post_visible, topic_table, topic_key, topic_board, topic_visible,
  member_table, member_key, registered, name_col, attachment_key, tables = if smf
    [*%w[messages id_msg id_topic id_board id_member body approved topics id_topic id_board approved members id_member date_registered member_name id_attach],
      %w[attachments messages topics boards members settings]]
  elsif phpbb
    state = engine == "phpbb30" ? "approved" : "visibility"
    [*%W[posts post_id topic_id forum_id poster_id post_text post_#{state} topics topic_id forum_id topic_#{state} users user_id user_regdate username attach_id],
      %w[attachments posts topics forums users]]
  else
    [*%w[posts pid tid fid uid message visible threads tid fid visible users uid regdate username aid],
      %w[attachments posts threads forums users]]
  end
created = []
old_preserve = ENV["PRESERVE_POST_FILES"]
begin
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
  BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
  created << BoardMove::NativeHistoryStore::TABLE
  db = BoardTransfer::Database.new(connection, prefix)
  owners = db.query("SELECT #{post_key},#{post_author} FROM {prefix}#{post_table} WHERE #{post_visible}=1 ORDER BY #{post_key}").rows.to_h
  check(owners.size == 4, "Expected the four synthetic published posts")
  guest = phpbb ? 1 : 0
  post, author = owners.find { |_, member| member != guest }
  guest_post, = owners.find { |_, member| member == guest }
  check(post && guest_post, "Expected registered and guest native posts")
  allowed = owners.keys.to_set
  original_attachments = db.query("SELECT * FROM {prefix}attachments ORDER BY #{attachment_key}").rows
  original_posts = db.query("SELECT * FROM {prefix}#{post_table} ORDER BY #{post_key}").rows
  original_accounts = db.query("SELECT #{member_key},#{registered},#{name_col} FROM {prefix}#{member_table} ORDER BY #{member_key}").rows
  files = [
    [701, post, "Held notes.txt", "Private synthetic notes\x00\xff".b, false],
    [702, post, "Previously released.html", "Synthetic document remains on hold".b, true],
    [703, guest_post, "Guest archive.zip", "Guest bytes\x00\xff".b * 40_000, false]
  ]
  check(files.last[3].bytesize > BoardMove::ProtectedPostFile::PART_BYTES, "Need a multi-part protected fixture")
  expected = lambda do |items, after = 50|
    items.map.with_index(1) do |(_, target, name, bytes, _), index|
      [{ id: after + index, post: target, name: name, released: false }, bytes]
    end
  end
  db.snapshot(write: true, commit: false) do
    ENV["PRESERVE_POST_FILES"] = "yes"
    issues = []
    writer = BoardMove::NativePostFileArchive.new(db, engine, issue: ->(*args) { issues << args })
    check(writer.enabled?, "Explicit held-file preservation not enabled")
    writer.prime([post, guest_post])
    history = BoardMove::NativeHistory.new(db, engine, Struct.new(:history_key).new(cipher))
    history.prepare
    files.each do |source_id, target, name, bytes, released|
      row = { "type" => "attachment", "id" => source_id, "post" => 100 + source_id,
        "name" => name, "file" => Digest::SHA256.hexdigest(bytes), "released" => released }
      writer.save(history, row, bytes, target)
    end
    history.finish
    check(issues.size == 3 && issues.all? { |kind, id, reason| kind == "protected_file" && files.map(&:first).include?(id) && reason.include?("encrypted history") },
      "Protected file retention warnings missing")
    heads, parts = [], []
    BoardMove::NativeHistoryStore.new(db, engine, cipher).read do |row|
      (row["kind"] == BoardMove::ProtectedPostFile::HEAD ? heads : parts) << row
    end
    check(heads.size == 3 && parts.size == 4 && heads.map { |row| row.fetch("post") } == files.map { |file| file[1] } &&
      heads.all? { |row| row.dig("data", "released") == false }, "Wrong authenticated post/file associations or release flags")
    check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history WHERE entry LIKE '%Held notes.txt%' OR entry LIKE '%Private synthetic notes%'").rows == [[0]],
      "Protected post attachment retained readable private text")
    check(db.query("SELECT * FROM {prefix}attachments ORDER BY #{attachment_key}").rows == original_attachments, "Pending files acquired native attachment rows")

    extract = lambda do |included = allowed, enabled: true, after: 50|
      if enabled
        ENV["PRESERVE_POST_FILES"] = "yes"
      else
        ENV.delete("PRESERVE_POST_FILES")
      end
      warnings = []
      reader = BoardMove::NativePostFileArchive.new(db, engine, issue: ->(*args) { warnings << args })
      feed = HeldFileRecords.new(db, engine, cipher)
      feed.register(reader)
      rows = HeldFileRows.new
      reader.export(rows, feed, included, after: after)
      [rows.result, warnings, feed.payload_reads]
    end
    check(extract.call == [expected.call(files), [], 1], "Protected return changed bytes, name, post ownership, release or generated ID")
    disabled = extract.call(allowed, enabled: false)
    check(disabled.first.empty? && disabled.last.zero? && disabled[1].size == 3 && disabled[1].all? { |kind, _, reason| kind == "attachment" && reason.include?("PRESERVE_POST_FILES") },
      "Default read returned a held attachment or accessed protected payload")
    check(extract.call(allowed, after: 900).first == expected.call(files, 900), "Recovered IDs collided with native attachment IDs")

    only_guest = files.select { |file| file[1] == guest_post }
    skip_registered = lambda do |result|
      check(result.first == expected.call(only_guest) && result[1].map { |kind, id, _| [kind, id] }.sort == [["attachment", 701], ["attachment", 702]] &&
        result[1].all? { |_, _, reason| reason.include?("original post or author") }, "Changed or excluded original post retained files or affected unrelated guest attachment")
    end
    scenario = lambda do |&block|
      db.query("SAVEPOINT held_post_change")
      begin
        block.call
      ensure
        db.query("ROLLBACK TO SAVEPOINT held_post_change")
        db.query("RELEASE SAVEPOINT held_post_change")
      end
      check(extract.call == [expected.call(files), [], 1], "Rollback did not restore held attachments")
      check(db.query("SELECT * FROM {prefix}attachments ORDER BY #{attachment_key}").rows == original_attachments, "Recovery touched native download rows")
    end
    scenario.call do
      db.update(post_table, post_key, post, body => "Legitimate post body edit")
      check(extract.call == [expected.call(files), [], 1], "Ordinary native edit invalidated held attachment")
    end
    scenario.call do
      target = db.query(<<~SQL).rows.first
        SELECT #{topic_key},#{topic_board} FROM {prefix}#{topic_table}
        WHERE #{topic_key}<>(SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}) AND #{topic_visible}=1 LIMIT 1
      SQL
      check(target, "Need another retained synthetic topic")
      db.update(post_table, post_key, post, post_topic => target[0], post_board => target[1])
      check(extract.call == [expected.call(files), [], 1], "Legitimate moved post invalidated held attachments")
    end
    scenario.call do
      db.update(post_table, post_key, post, post_author => guest)
      skip_registered.call(extract.call)
    end
    scenario.call do
      db.query("UPDATE {prefix}#{member_table} SET #{registered}=#{registered}+1 WHERE #{member_key}=#{author}")
      skip_registered.call(extract.call)
    end
    scenario.call do
      db.update(post_table, post_key, post, post_visible => 0)
      skip_registered.call(extract.call)
    end
    scenario.call do
      topic = db.query("SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}").rows.dig(0, 0)
      db.update(topic_table, topic_key, topic, topic_visible => 0)
      skip_registered.call(extract.call)
    end
    scenario.call do
      db.query("DELETE FROM {prefix}#{post_table} WHERE #{post_key}=#{post}")
      skip_registered.call(extract.call)
    end
    skip_registered.call(extract.call(allowed - [post]))
    excluded = extract.call(Set.new)
    check(excluded.first.empty? && excluded[1].size == 3 && excluded[1].all? { |kind, _, reason| kind == "attachment" && reason.include?("original post or author") },
      "An excluded post recovered protected file bytes")
    check(issues.none? { |_, _, reason| reason.match?(/Held notes|Guest archive|Previously released|Private synthetic/) }, "Native review disclosed a protected filename or file text")
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows == [[1]], "Rollback left protected native file records")
  check(db.query("SELECT * FROM {prefix}attachments ORDER BY #{attachment_key}").rows == original_attachments, "Rollback changed existing native attachments")
  check(db.query("SELECT * FROM {prefix}#{post_table} ORDER BY #{post_key}").rows == original_posts, "Rollback changed native posts")
  check(db.query("SELECT #{member_key},#{registered},#{name_col} FROM {prefix}#{member_table} ORDER BY #{member_key}").rows == original_accounts,
    "Rollback changed native owner identities")
  puts "#{engine}: encrypted held-source and previously released files, exact multipart/guest return, held defaults, edits, moves, identity, approvals, exclusions and rollback passed"
ensure
  ENV["PRESERVE_POST_FILES"] = old_preserve
  db.query("DROP TABLE #{created.map { |table| "{prefix}#{table}" }.join(',')}") if created.any?
  connection.close
end
