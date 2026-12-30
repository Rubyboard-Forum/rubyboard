#!/usr/bin/env ruby
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa100 ruby test/ops/native_mail_details.rb
# Read stock table definitions only. All data lives in a new disposable schema.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_source"
require_relative "../../lib/board_move/native_target"

class DetailPackage
  attr_reader :history_key, :rows
  def initialize(key)
    @history_key, @rows = key, []
  end
  def add(kind, **fields) = @rows << fields.transform_keys(&:to_s).merge("type" => kind)
  def add_history(*) = raise("Protected details exposed as staff history")
end

class DetailWriter < BoardMove::NativeTarget
  Accounts = Struct.new(:ids) do
    def guest?(*) = false
  end

  def install(rows, history, members)
    @accounts = Accounts.new(members.to_h { |id| [id, id] })
    @issues, @file_parents, @history = [], Set.new, history
    @inbox, @sent, @unread = Hash.new(0), Hash.new(0), Hash.new(0)
    @draft_links = BoardMove::NativeDraftLinks.new(@db, @engine, issue: method(:record_issue))
    rows.each { |row| message(row) }
    @issues
  end
end

class DetailReader < BoardMove::NativeSource
  def exported(key, members)
    @package, @members = DetailPackage.new(key), members
    @file_archive = BoardMove::NativeMailFileArchive::Reader.new(@db, @engine, issue: method(:issue), preserve: "no")
    history = BoardMove::NativeHistory.new(@db, @engine, @package)
    history.export(members: members, forums: Set.new, topics: Set.new, posts: Set.new, issue: method(:issue))
    messages(history)
    raise "Private detail leaked in review" if @package.rows.select { |row| row["type"] == "issue" }.to_s.include?("PrivateEdit")
    @package.rows.reject { |row| row["type"] == "issue" }.to_h { |row| [row.fetch("body"), row] }
  end
end

def check(condition, message)
  raise message unless condition
end

template, prefix = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic schema templates and a disposable local lab" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && prefix&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
check(conn.query("SELECT @@skip_networking").rows == [[1]], "Socket-only lab required")
schema = "rb_mail_details52_#{SecureRandom.hex(8)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
    "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }.each do |engine, suffix|
    db = BoardTransfer::Database.new(conn, "#{engine}_")
    phpbb = engine.start_with?("phpbb")
    people, identifier, stamp, name, table, column, delivery, body = if phpbb
      %w[users user_id user_regdate username privmsgs message_subject privmsgs_to message_text]
    elsif engine == "mybb18"
      %w[users uid regdate username privatemessages subject privatemessages message]
    else
      %w[members id_member date_registered member_name personal_messages subject pm_recipients body]
    end
    [table, delivery].uniq.each do |part|
      db.query("CREATE TABLE {prefix}#{part} LIKE #{template}.#{prefix}#{suffix}_#{part}")
      db.query("ALTER TABLE {prefix}#{part} ENGINE=InnoDB")
    end
    db.query("CREATE TABLE {prefix}#{people} (#{identifier} INT PRIMARY KEY, #{stamp} INT, #{name} VARCHAR(80)) ENGINE=InnoDB")
    members = Set[10, 11, 12]
    members.each { |id| db.insert(people, identifier => id, stamp => 100 + id, name => "Member#{id}") }
    key = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    BoardMove::NativeHistoryStore.new(db, engine, key).prepare!
    db = BoardTransfer::Database.new(conn, "#{engine}_")
    now = Time.now.to_i
    proof = { "engine" => "phpbb33", "fields" => { "icon_id" => 12, "message_edit_reason" => "PrivateEdit ¡<b>&amp;</b>",
      "message_edit_user" => 99, "message_edit_time" => now - 3, "message_edit_count" => 4, "bbcode_bitfield" => "FA==" } }
    icon = { "engine" => "mybb18", "fields" => { "icon" => 33 } }
    seed = { "type" => "message", "sender" => 10, "recipient" => 11, "read" => true,
      "time" => now - 60, "imported_until" => now + 300, "subject" => "Hello" }
    rows = [proof, icon, nil].each_with_index.map do |details, i|
      seed.merge("id" => i + 1, "details" => details, "body" => "Fixture #{i}").compact
    end
    read = ->(allowed = members) { DetailReader.new(db, engine).exported(key, allowed) }
    write = lambda do |input, prepared|
      history = BoardMove::NativeHistory.new(db, engine, DetailPackage.new(key))
      history.prepare if prepared
      issues = DetailWriter.new(db, engine).install(input, history, members)
      history.finish
      check(!issues.to_s.include?("PrivateEdit"), "Review contained private data")
      check(issues.to_s.include?("mail_details"), "No handling notice")
    end
    switches = { "enable_bbcode" => 1, "enable_magic_url" => 1, "enable_sig" => 1, "enable_smilies" => 1, "bbcode_uid" => "abc123xy" }
    neutral = switches.transform_values { |v| v.is_a?(Integer) ? 0 : "" }
    phpbb_details = proof.merge("fields" => proof["fields"].merge(switches))
    mybb_details = icon.merge("fields" => { "icon" => 33, "smilieoff" => 0, "includesig" => 1 })
    smf_details = { "engine" => "smf21", "fields" => { "from_name" => "PrivateEdit &amp; Ñ" } }
    # Emulate actual source fields on unbound messages, then ensure the
    # native writer never activates them, even on a same-family move.
    db.snapshot(write: true) do
      write.call(rows.map { |row| row.except("imported_until") }, false)
      check(read.call.size == 3 && read.call.values.none? { |r| r.key?("details") }, "Missing key did not omit details")
      if phpbb
        db.query("UPDATE {prefix}privmsgs SET enable_bbcode=1,enable_magic_url=1,enable_sig=1,enable_smilies=1,bbcode_uid='abc123xy'")
        expected = { "engine" => engine, "fields" => { "icon_id" => 0, "message_edit_reason" => "",
          "message_edit_user" => 0, "message_edit_count" => 0, "message_edit_time" => 0, "bbcode_bitfield" => "" }.merge(switches) }
      elsif engine == "mybb18"
        db.query("UPDATE {prefix}privatemessages SET smilieoff=0")
        expected = { "engine" => engine, "fields" => { "icon" => 0, "smilieoff" => 0, "includesig" => 0 } }
        check(read.call.values.map { |r| r["details"] } == [expected] * 3, "Enabled emoticons treated as neutral")
        db.query("UPDATE {prefix}privatemessages SET includesig=1 WHERE uid=11")
        shared = expected.merge("fields" => expected["fields"].except("includesig"))
        check(read.call.values.map { |r| r["details"] } == [shared] * 3, "Conflicting copy settings crossed mailboxes")
        db.query("UPDATE {prefix}privatemessages SET includesig=1, icon=33")
        expected = mybb_details
      else
        db.query("UPDATE {prefix}personal_messages SET from_name=''")
        check(read.call.values.none? { |r| r["details"] }, "Blank SMF sender created evidence")
        db.query("UPDATE {prefix}personal_messages SET from_name='member10'")
        check(read.call.values.all? { |r| r.dig("details", "fields", "from_name") == "member10" }, "Case-only sender change lost")
        db.query("UPDATE {prefix}personal_messages SET from_name='PrivateEdit &amp; Ñ'")
        expected = smf_details.merge("engine" => engine)
      end
      check(read.call.values.map { |r| r["details"] } == [expected] * 3, "Literal native detail capture failed")
    end
    db.snapshot(write: true) do
      originals = [phpbb_details, mybb_details, smf_details]
      write.call(rows.each_with_index.map { |row, i| row.merge("details" => originals[i]) }, true)
      if phpbb
        columns = switches.keys.join(",")
        check(db.query("SELECT #{columns} FROM {prefix}privmsgs").rows == [neutral.values] * 3, "Activated parser or signature")
        changes = switches.keys.map { |key| "#{key}=#{key == "bbcode_uid" ? "'changed'" : "1"}" }
      elsif engine == "mybb18"
        check(db.query("SELECT smilieoff,includesig FROM {prefix}privatemessages").rows == [[1, 0]] * 6, "Activated smileys or signature")
        changes = ["smilieoff=0", "includesig=1"]
      else
        check(db.query("SELECT from_name FROM {prefix}personal_messages").rows == [["Member10"]] * 3, "Historical name assigned as sender")
        changes = ["from_name='Replacement'"]
      end
      returned = read.call
      originals.each_with_index do |details, i|
        check(returned.fetch("Fixture #{i}")["details"] == details, "Encrypted display metadata changed across profiles")
      end
      changes.each do |change|
        db.query("SAVEPOINT edit_marker")
        db.query("UPDATE {prefix}#{table} SET #{change}")
        check(read.call.empty?, "Changed parser or sender bypassed verified deadline")
        db.query("ROLLBACK TO SAVEPOINT edit_marker")
      end
    end
    # The v51 writer saved these original subsets. The newer reader must
    # neither extend them with default flags nor change their proof format.
    db.snapshot(write: true, commit: true) do
      write.call(rows, true)
      if phpbb
        columns = proof.fetch("fields").keys.join(",")
        actual = db.query("SELECT #{columns} FROM {prefix}privmsgs").rows
        check(actual == [[0, "", 0, 0, 0, ""]] * 3, "Native fields activated")
      elsif engine == "mybb18"
        check(db.query("SELECT icon FROM {prefix}privatemessages").rows == [[0]] * 6, "Native icons activated")
      end
      store = BoardMove::NativeHistoryStore.new(db, engine, key)
      archive = []
      store.read { |row| archive << row }
      metadata = archive.select { |row| row["kind"] == "mail_details" }
      legacy_columns = if phpbb
        %w[icon_id message_edit_reason message_edit_user message_edit_time message_edit_count bbcode_bitfield]
      elsif engine == "mybb18"
        ["icon"]
      end
      baseline = Digest::SHA256.hexdigest(JSON.generate([engine, legacy_columns]))
      check(metadata.all? { |r| r.dig("data", "baseline") == baseline }, "Earlier evidence baseline changed")
      check(archive.size == 5 && metadata.size == 2 && metadata.all? { |r| r["expires"] == now + 300 }, "Missing protected evidence")
      check(!db.query("SELECT entry FROM {prefix}rubyboard_history").rows.to_s.include?("PrivateEdit"), "Plaintext in archive")
      letters = read.call
      check(letters.fetch("Fixture 0").values_at("details", "imported_until") == [proof, now + 300], "Missing protected edits")
      check(letters.fetch("Fixture 1")["details"] == icon, "Lost protected icon")
      check(!letters.fetch("Fixture 2").key?("details"), "Invented private details")
      changes = ["UPDATE {prefix}#{people} SET #{stamp}=42 WHERE #{identifier}=11",
        "UPDATE {prefix}#{table} SET #{column}='Changed'",
        "UPDATE {prefix}#{table} SET #{body}='Changed'",
        "UPDATE {prefix}#{delivery} SET #{identifier}=12 WHERE #{identifier}=11"]
      changes.each do |change|
        db.query("SAVEPOINT metadata_change")
        db.query(change)
        check(read.call.values.none? { |r| r["details"] }, "Changed letter recovered protected details")
        db.query("ROLLBACK TO SAVEPOINT metadata_change")
      end
      if phpbb
        db.query("SAVEPOINT native_change")
        db.query("UPDATE {prefix}privmsgs SET icon_id=123,message_edit_reason='Edited &amp; text',message_edit_user=998,message_edit_count=2,message_edit_time=42,bbcode_bitfield='Zulu'")
        current = { "engine" => engine, "fields" => { "icon_id" => 123, "message_edit_reason" => "Edited &amp; text",
          "message_edit_user" => 998, "message_edit_time" => 42, "message_edit_count" => 2, "bbcode_bitfield" => "Zulu" }.merge(neutral) }
        check(read.call.values.map { |r| r["details"] } == [current] * 3, "Native edits lost or mixed")
        db.query("ROLLBACK TO SAVEPOINT native_change")
      elsif engine == "mybb18"
        db.query("SAVEPOINT native_change")
        db.query("UPDATE {prefix}privatemessages SET icon=51 WHERE uid=11")
        check(read.call.values.none? { |r| r["details"] }, "Different native icons treated as identical")
        db.query("UPDATE {prefix}privatemessages SET icon=51 WHERE uid=10")
        check(read.call.values.map { |r| r.dig("details", "fields", "icon") } == [51] * 3, "Current native icons lost")
        db.query("ROLLBACK TO SAVEPOINT native_change")
      end
      db.query("SAVEPOINT duplicate")
      store.read(writing: true) { |_| }
      store.append(metadata.first.merge("origin" => SecureRandom.hex(16)))
      store.finish
      check(!read.call.fetch("Fixture 0").key?("details"), "Ambiguous originals were returned")
      db.query("ROLLBACK TO SAVEPOINT duplicate")
      check(read.call.fetch("Fixture 0")["details"] == proof, "Rollback damaged original")

      # Stage an older native letter directly. No sleep or process-wide
      # clock changes are needed to exercise a past authenticated cutoff.
      history = BoardMove::NativeHistory.new(db, engine, DetailPackage.new(key))
      history.prepare
      adapter = BoardMove::MailItem.adapter(db, engine)
      expired = BoardMove::MailItem.expand(rows.first.merge("body" => "Past cutoff", "imported_until" => now - 1))
      ids = []
      adapter.write(expired, subject: "Hello", issue: ->(*) { raise "Failed expired letter fixture" }) { |id, _| ids << id }
      ids = adapter.written_ids if engine == "mybb18"
      check(history.save_mail_deadline(expired, ids: ids, expires: now - 1), "Could not bind old letter")
      history.finish
      check(read.call.fetch("Past cutoff").values_at("details", "imported_until") == [nil, now - 1], "Expired detail recovered")
    end
    store = BoardMove::NativeHistoryStore.new(db, engine, key)
    count, approval = store.prune
    check(count == 1, "Expected one expired original")
    store.prune(apply: approval)
    db.snapshot(write: false) do
      check(store.read.count == 6, "Prune dropped an unrelated or durable record")
      check(read.call.fetch("Past cutoff").values_at("details", "imported_until") == [nil, now - 1], "Pruning renewed a letter")
      check(read.call.fetch("Fixture 1")["details"] == icon, "Prune damaged active details")
    end
    puts "#{engine}: inactive fields, native capture, legacy and current protected return, stale copies, rollback and expiry passed"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
