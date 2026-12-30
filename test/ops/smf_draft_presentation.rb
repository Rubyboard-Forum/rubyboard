#!/usr/bin/env ruby
# Direct native source, protected SMF 2.0 intermediary, and SMF 2.1
# destination integration. All native tables live in a new scratch database.
require "tmpdir"
require "securerandom"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_post_drafts"

template, root = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose a disposable synthetic schema and private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && root&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Private socket-only laboratory required" unless connection.query("SELECT @@skip_networking").rows == [[1]]

class PresentationFixture
  attr_reader :history_key, :drafts
  def initialize(cipher)
    @history_key = cipher
    @drafts = []
  end
  def add(kind, **row)
    @drafts << row.merge("type" => kind) if kind == "draft"
  end
  def add_history(*) = nil
end

Accounts = Struct.new(:ids) do
  def guest?(_) = false
end

def check(value, error)
  raise error unless value
end

def assign_setting(db, name, value)
  db.query("DELETE FROM {prefix}settings WHERE variable='#{name}'")
  db.insert("settings", variable: name, value: value)
end

def prepare_fixture(connection, template, base, prefix, engine)
  suffix = engine == "smf21" ? "smf" : "s20"
  db = BoardTransfer::Database.new(connection, prefix)
  tables = %w[members boards topics messages settings message_icons]
  tables << "user_drafts" if engine == "smf21"
  tables.each do |table|
    reference = "#{template}.#{base}#{suffix}_#{table}"
    db.query("CREATE TABLE {prefix}#{table} LIKE #{reference}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{reference}") unless table == "user_drafts"
  end
  assign_setting(db, "drafts_keep_days", "0")
  assign_setting(db, "drafts_post_enabled", "1")
  assign_setting(db, "messageIcons_enable", "0")
  db
end

def identities(db, last: false)
  members = db.query("SELECT id_member FROM {prefix}members WHERE id_member>0 ORDER BY id_member").rows.flatten
  pairs = db.query("SELECT id_board,id_topic FROM {prefix}topics WHERE approved=1 ORDER BY id_topic").rows
  owner = last ? members.last : members.first
  forum, topic = last ? pairs.last : pairs.first
  check(owner && forum && topic, "Synthetic fixture has no owner or topic")
  [owner, forum, topic]
end

def live_rows(db, engine, cipher, issue, included)
  owner, forum, topic = included
  collector = PresentationFixture.new(cipher)
  history = BoardMove::NativeHistory.new(db, engine, collector)
  db.snapshot do
    history.export(members: Set[owner], forums: Set[forum], topics: Set[topic], posts: Set.new, issue: issue)
    BoardMove::NativePostDrafts.new(db, engine, issue: issue).export(collector, history: history,
      members: Set[owner], forums: Set[forum], topics: Set[topic], parents: { topic => forum })
  end
  collector.drafts
end

def write_rows(db, engine, cipher, issue, source_rows, source, destination, commit:)
  old_owner, old_forum, old_topic = source
  owner, forum, topic = destination
  db.snapshot(write: true, commit: commit) do
    history = BoardMove::NativeHistory.new(db, engine, PresentationFixture.new(cipher))
    history.prepare if BoardMove.preserve_drafts?
    writer = BoardMove::NativePostDrafts.new(db, engine, issue: issue)
    source_rows.each do |row|
      writer.register(row)
      writer.write(row, accounts: Accounts.new({old_owner=>owner}), forums: {old_forum=>forum},
        topics: {old_topic=>topic}, parents: {old_topic=>forum}, history: history)
    end
    history.finish
    writer.approval_input
  end
end

def projection(rows)
  rows.to_h { |row| [row.fetch("subject"), row.slice("body", "markup", "smf_presentation", "time")] }
end

schema = "rb_smf_draft55_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  source = prepare_fixture(connection, template, root, "original_", "smf21")
  middle = prepare_fixture(connection, template, root, "legacy_", "smf20")
  dest = prepare_fixture(connection, template, root, "final_", "smf21")
  original_ids = identities(source)
  middle_ids = identities(middle, last: true)
  dest_ids = identities(dest, last: true)
  source_owner, source_forum, source_topic = original_ids
  now = Time.now.to_i - 60
  stock = { "smileys_enabled" => 0, "icon" => "thumbup", "locked" => 1, "is_sticky" => 1 }
  custom = { "smileys_enabled" => 1, "icon" => "custom_icon", "locked" => 2, "is_sticky" => 1 }
  ordinary = { "smileys_enabled" => 1, "icon" => "xx", "locked" => 0, "is_sticky" => 0 }
  [stock, custom, ordinary].each_with_index do |fields, index|
    source.insert("user_drafts", id_member: source_owner, id_board: source_forum,
      id_topic: index.zero? ? source_topic : 0, type: 0, poster_time: now,
      subject: "Synthetic original #{index}", body: "Private editable text", **fields.transform_keys(&:to_sym))
  end
  source.insert("user_drafts", id_member: source_owner, id_board: 0, id_topic: 0, type: 1,
    poster_time: now, subject: "Synthetic PM", body: "Private PM", to_list: '{"to":[],"bcc":[]}')
  warnings = []
  issue = ->(*args) { warnings << args }
  Dir.mktmpdir("smf-draft-presentation") do |dir|
    path = File.join(File.realpath(dir), "history")
    BoardMove::HistoryCipher.generate(path)
    ENV["HISTORY_KEY_FILE"] = path
    cipher = BoardMove::HistoryCipher.load!
    ENV["PRESERVE_DRAFTS"] = "no"
    originals = live_rows(source, "smf21", cipher, issue, original_ids)
    check(originals.size == 3, "Private forum drafts or PM isolation failed")
    check(originals.find { |r| r["subject"] == "Synthetic original 0" }.fetch("smf_presentation") == stock &&
      originals.find { |r| r["subject"] == "Synthetic original 1" }.fetch("smf_presentation") == custom,
      "Native source presentation evidence was changed")
    check(!originals.find { |r| r["subject"] == "Synthetic original 2" }.key?("smf_presentation"), "Default-only source changed ordinary draft records")

    before_posts = dest.query("SELECT id_msg,subject,body FROM {prefix}messages ORDER BY id_msg").rows
    before_topics = dest.query("SELECT id_topic,locked,is_sticky FROM {prefix}topics ORDER BY id_topic").rows
    # Default write leaves native composer flags unchanged and reports loss.
    write_rows(dest, "smf21", cipher, issue, originals, original_ids, dest_ids, commit: false)
    check(dest.query("SELECT COUNT(*) FROM {prefix}user_drafts").rows == [[0]], "Default trial left live drafts")
    check(warnings.any? { |kind, _, reason| kind == "draft" && reason.include?("without protected draft") }, "Default write silently dropped native flags")
    # Inspect uncommitted default-write values explicitly.
    dest.snapshot(write: true, commit: false) do
      writer = BoardMove::NativePostDrafts.new(dest, "smf21", issue: issue)
      owner, forum, topic = dest_ids
      writer.register(originals.first)
      writer.write(originals.first, accounts: Accounts.new({source_owner=>owner}), forums: {source_forum=>forum},
        topics: {source_topic=>topic}, parents: {source_topic=>forum})
      check(dest.query("SELECT smileys_enabled,icon,locked,is_sticky FROM {prefix}user_drafts").rows == [[1,"xx",0,0]],
        "Default move activated native draft flags")
    end

    ENV["PRESERVE_DRAFTS"] = "yes"
    [[middle,"smf20"],[dest,"smf21"]].each do |db, engine|
      BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
    end
    middle = BoardTransfer::Database.new(connection, "legacy_")
    dest = BoardTransfer::Database.new(connection, "final_")
    fingerprint = ->(db) { db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows }
    initial_history = fingerprint.call(middle)
    trial_approval = write_rows(middle, "smf20", cipher, issue, originals, original_ids, middle_ids, commit: false)
    check(fingerprint.call(middle) == initial_history, "SMF 2.0 trial changed protected history")
    approval = write_rows(middle, "smf20", cipher, issue, originals, original_ids, middle_ids, commit: true)
    check(trial_approval == approval, "Protected-only draft trial decision changed")
    intermediary = live_rows(middle, "smf20", cipher, issue, middle_ids)
    check(projection(intermediary) == projection(originals), "SMF 2.0 protected-only intermediary lost source values")
    check(intermediary.all? { |r| r["member"] == middle_ids[0] && r["forum"] == middle_ids[1] }, "Intermediary owner/forum not mapped")

    initial_history = fingerprint.call(dest)
    trial_approval = write_rows(dest, "smf21", cipher, issue, intermediary, middle_ids, dest_ids, commit: false)
    check(fingerprint.call(dest) == initial_history && dest.query("SELECT COUNT(*) FROM {prefix}user_drafts").rows == [[0]],
      "SMF 2.1 trial changed protected or native drafts")
    approval = write_rows(dest, "smf21", cipher, issue, intermediary, middle_ids, dest_ids, commit: true)
    check(trial_approval == approval, "Selected SMF presentation decision changed between trial/apply")
    stored = dest.query("SELECT id_draft,subject,smileys_enabled,icon,locked,is_sticky FROM {prefix}user_drafts ORDER BY subject").rows
    check(stored.map { |r| r.drop(2) } == [[0,"thumbup",0,0],[1,"xx",0,0],[1,"xx",0,0]],
      "SMF destination did not reapply only safe selected composer values")
    returned = live_rows(dest, "smf21", cipher, issue, dest_ids)
    check(projection(returned) == projection(originals), "SMF protected return lost original inactive moderation or icon values")
    first = stored.first.first
    dest.snapshot(write: true, commit: false) do
      dest.update("user_drafts", "id_draft", first, smileys_enabled: 1)
      # Read without a nested transaction. The exact native binding rejects
      # the old protected original and falls back to the current native draft.
      collector = PresentationFixture.new(cipher)
      history = BoardMove::NativeHistory.new(dest, "smf21", collector)
      owner, forum, topic = dest_ids
      history.export(members: Set[owner], forums: Set[forum], topics: Set[topic], posts: Set.new, issue: issue)
      BoardMove::NativePostDrafts.new(dest, "smf21", issue: issue).export(collector, history: history,
        members: Set[owner], forums: Set[forum], topics: Set[topic], parents: { topic => forum })
      changed = collector.drafts.find { |r| r["id"] == first }
      check(changed && changed.fetch("smf_presentation") == { "smileys_enabled"=>1, "icon"=>"thumbup", "locked"=>0, "is_sticky"=>0 },
        "Native draft edit revived stale protected moderation settings")
    end
    # A stock icon slug is only an available selection in custom-icon
    # mode when its definition is unique in the current board's list.
    dest.snapshot(write: true, commit: false) do
      assign_setting(dest, "messageIcons_enable", "1")
      dest.query("DELETE FROM {prefix}message_icons WHERE BINARY filename='thumbup'")
      owner, forum, topic = dest_ids
      row = returned.find { |r| r["subject"] == "Synthetic original 0" }
      adapter = BoardMove::SmfPostDrafts.new(dest, "smf21")
      chosen = lambda do
        native = adapter.write(row, issue: issue, restore_presentation: true)
        dest.query("SELECT icon,smileys_enabled,locked,is_sticky FROM {prefix}user_drafts WHERE id_draft=#{native}").rows.fetch(0)
      end
      check(chosen.call == ["xx",0,0,0], "Unavailable custom-set icon was selected")
      dest.insert("message_icons", title: "Synthetic stock icon", filename: "thumbup", id_board: 0, icon_order: 1)
      check(chosen.call == ["thumbup",0,0,0], "Unambiguous configured stock icon not selected")
      dest.insert("message_icons", title: "Ambiguous stock icon", filename: "thumbup", id_board: forum, icon_order: 2)
      check(chosen.call == ["xx",0,0,0], "Ambiguous configured stock icon was selected")
      unsafe = row.merge("smf_presentation" => stock.merge("icon" => "../path"))
      native = adapter.write(unsafe, issue: issue, restore_presentation: true)
      check(dest.query("SELECT icon FROM {prefix}user_drafts WHERE id_draft=#{native}").rows == [["xx"]],
        "Unsafe original icon became an active native value")
    end
    ENV["PRESERVE_DRAFTS"] = "no"
    unprotected = live_rows(dest, "smf21", cipher, issue, dest_ids)
    check(unprotected.find { |r| r["id"] == first }.fetch("smf_presentation").values_at("locked","is_sticky") == [0,0],
      "Opt-out export exposed inactive original moderation intent")
    check(dest.query("SELECT id_msg,subject,body FROM {prefix}messages ORDER BY id_msg").rows == before_posts &&
      dest.query("SELECT id_topic,locked,is_sticky FROM {prefix}topics ORDER BY id_topic").rows == before_topics,
      "Draft migration changed live posts or topic moderation controls")
    puts "SMF 2.1 source → SMF 2.0 protected-only intermediary → SMF 2.1 selected native restore, exact protected return, stale flag edit and opt-out passed"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
