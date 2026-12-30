#!/usr/bin/env ruby
# Clone only synthetic installer table definitions from a disposable local lab.
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_draft_links"

abort "Choose a disposable socket-only lab" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET"))
template = ENV.fetch("TEMPLATE_DB") { ENV.fetch("DB_NAME") }
abort "Invalid synthetic template identifier" unless /\A[A-Za-z0-9_]{1,60}\z/.match?(template)
options = { socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"), encoding: "utf8mb4",
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]) }
admin = Trilogy.new(**options, database: template)
abort "Use a private socket-only server" unless admin.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_draft_deadline_#{SecureRandom.hex(6)}"
admin.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
connection = Trilogy.new(**options, database: schema)

class DeadlinePackage
  attr_reader :history_key, :rows
  def initialize(cipher) = (@history_key, @rows = cipher, [])
  def add(kind, **row)
    raise "Unexpected private record" unless kind == "mail_draft"
    @rows << BoardMove::MailDraft.validate!(row.merge("type" => kind))
  end
  def add_history(*) = raise("Unexpected unrelated history")
end

def check(value, error)
  raise error unless value
end

def invalid
  yield
  raise "Malformed metadata accepted"
rescue BoardMove::Invalid
  # Expected rejection.
end

begin
  Dir.mktmpdir("draft-deadline40") do |dir|
    key = File.join(File.realpath(dir), "history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key
    cipher = BoardMove::HistoryCipher.load!
    %w[smf21 mybb18].each do |engine|
      smf = engine == "smf21"
      prefix = smf ? "smf_" : "mybb_"
      db = BoardTransfer::Database.new(connection, prefix)
      tables = smf ? %w[members settings user_drafts personal_messages pm_recipients] : %w[users privatemessages]
      tables.each { |name| db.query("CREATE TABLE {prefix}#{name} LIKE #{template}.#{prefix}#{name}") }
      db.require_transactional!(tables)
      if smf
        db.insert("settings", variable: "drafts_keep_days", value: "7")
        db.insert("settings", variable: "drafts_pm_enabled", value: "1")
      end
      BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
      db = BoardTransfer::Database.new(connection, prefix)
      accounts = BoardMove::NativeAccounts.new(db, engine, SecureRandom.hex(12))
      %w[Writer Peer Other].each_with_index { |name, i| accounts.add("id" => i + 1, "name" => name, "time" => Time.now.to_i - 1000) }
      writer, peer, other = accounts.ids.values_at(1, 2, 3)
      members = [writer, peer, other].to_set
      stamp = Time.now.to_i - 120
      table, id_field, owner_field, account_table, account_key, account_name, body_field = if smf
        %w[user_drafts id_draft id_member members id_member member_name body]
      else
        %w[privatemessages pmid uid users uid username message]
      end
      native_rows = -> { db.query("SELECT * FROM {prefix}#{table} ORDER BY #{id_field}").rows }
      rows_by_subject = -> { db.query("SELECT subject,#{id_field} FROM {prefix}#{table}").rows.to_h }
      store = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
      sealed = -> { BoardMove::NativeHistory.new(db, engine, DeadlinePackage.new(cipher)).records(BoardMove::NativeMailDraftDeadline::KIND).to_a }
      issues = []
      report = ->(kind, id, reason) { check(!reason.include?("Private fixture"), "Draft text exposed in warning"); issues << [kind, id, reason] }
      links = -> { BoardMove::NativeDraftLinks.new(db, engine, issue: report) }
      original = ->(i, **extra) { { "type"=>"mail_draft", "id"=>i, "member"=>1, "time"=>stamp,
        "subject"=>"Draft #{i}", "body"=>"Private fixture writing #{i}", "to"=>[2], "bcc"=>[3] }.merge(extra.transform_keys(&:to_s)) }
      recover = lambda do |preserve, included = members|
        ENV["PRESERVE_DRAFTS"] = preserve ? "yes" : "no"
        out = DeadlinePackage.new(cipher)
        issues.clear
        db.snapshot do
          history = BoardMove::NativeHistory.new(db, engine, out)
          history.export(members: included, forums: Set.new, topics: Set.new, posts: Set.new, issue: report)
          source = links.call
          source.watch_replies(included, history: history)
          source.export(out, included, history: history)
        end
        out.rows.to_h { |row| [row.fetch("subject"), row] }
      end
      write = lambda do |rows, preserve: true, commit: true|
        ENV["PRESERVE_DRAFTS"] = preserve ? "yes" : "no"
        db.snapshot(write: true, commit: commit) do
          history = BoardMove::NativeHistory.new(db, engine, DeadlinePackage.new(cipher))
          history.prepare if preserve
          destination = links.call
          rows.each { |row| destination.prepare(row, Set.new) }
          check(destination.deadline_metadata? == rows.any? { |row| row["imported_until"] }, "Wrong prepared deadline detection")
          rows.each { |row| check(destination.write(row, accounts, history: history), "Native draft unavailable") }
          history.finish
          destination.deadline_approval_input
        end
      end
      ENV["PRESERVE_DRAFTS"] = "yes"
      invalid { links.call.write(original.call(90, imported_until: stamp + 3600), accounts) }
      check(native_rows.call.empty?, "Unprepared metadata write inserted a native draft")
      short = stamp + 3600
      long = stamp + 20 * 86_400
      approval = write.call([original.call(1, imported_until: long)], commit: false)
      check(approval && write.call([original.call(1, imported_until: long)], commit: false) == approval, "Rehearsal bound provisional native IDs")
      if smf
        db.query("UPDATE {prefix}settings SET value='3' WHERE variable='drafts_keep_days'")
        check(write.call([original.call(1, imported_until: long)], commit: false) != approval, "Changed native cutoff kept old approval decision")
        db.query("UPDATE {prefix}settings SET value='7' WHERE variable='drafts_keep_days'")
      end
      check(native_rows.call.empty? && sealed.call.empty?, "Rehearsal left a draft or deadline")
      expires = Time.now.to_i + 4
      write.call([original.call(1, imported_until: short), original.call(2, imported_until: long), original.call(3),
        original.call(4, imported_until: expires), original.call(5, imported_until: short),
        original.call(6, imported_until: short), original.call(7, imported_until: short, member: 3)])
      write.call([original.call(8, imported_until: short)], preserve: false)
      native_ids = rows_by_subject.call
      metadata = sealed.call
      check(metadata.size == 6, "An opted-out draft or unspecified deadline was archived")
      check(metadata.all? { |row| row.fetch("data").keys.sort == %w[cutoff draft owner] && !row.key?("expires") }, "Protected metadata must contain only the cutoff and digests")
      invalid { BoardMove::HistoryRecord.validate!(metadata.first.merge("data" => metadata.first.fetch("data").merge("to" => peer))) }
      check(metadata.none? { |row| JSON.generate(row).include?("Private fixture") }, "Draft writing in protected archive")
      original_native = native_rows.call
      returned = recover.call(true)
      check(returned.fetch("Draft 1").fetch("imported_until") == short, "Earlier explicit deadline lost")
      expected_long = smf ? stamp + 7 * 86_400 : long
      check(returned.fetch("Draft 2").fetch("imported_until") == expected_long, "Native stricter deadline lost")
      check(returned.fetch("Draft 1").values_at("to", "bcc", "body") == [[peer], [other], "Private fixture writing 1"], "Native writing or addressing changed")
      check(returned.fetch("Draft 3")["imported_until"] == (smf ? stamp + 7 * 86_400 : nil), "Invented a cutoff")
      check(returned.fetch("Draft 8")["imported_until"] == (smf ? stamp + 7 * 86_400 : nil), "Opt-out write changed native semantics")
      check(recover.call(false) == returned, "Opt-out read discarded a previously retained cutoff")
      check(native_rows.call == original_native, "Return read edited native draft rows")
      check(recover.call(false, [peer, other].to_set).values.none? { |row| row["member"] == writer }, "Excluded owner draft recovered")
      if smf
        db.query("UPDATE {prefix}settings SET value='1' WHERE variable='drafts_keep_days'")
        check(recover.call(false).fetch("Draft 2").fetch("imported_until") == stamp + 86_400, "Current stricter native deadline extended")
        db.query("UPDATE {prefix}settings SET value='30' WHERE variable='drafts_keep_days'")
        check(recover.call(true).fetch("Draft 2").fetch("imported_until") == expected_long, "Earlier native cutoff lost after retention policy relaxed")
      end
      db.update(table, id_field, native_ids.fetch("Draft 5"), body_field => "Edited native draft")
      db.query("DELETE FROM {prefix}#{table} WHERE #{id_field}=#{native_ids.fetch('Draft 6')}")
      changed = recover.call(false)
      check(changed.fetch("Draft 5").fetch("body") == "Edited native draft" && changed.fetch("Draft 5")["imported_until"] != short, "Stale deadline attached to edited writing")
      check(!changed.key?("Draft 6"), "Deleted draft resurrected")
      db.update(account_table, account_key, other, account_name => "ReusedHandle")
      check(recover.call(true).fetch("Draft 7")["imported_until"] != short, "Stale deadline attached to reused account")
      # An elapsed cutoff must still suppress the existing native draft after
      # normal history pruning. Forget-drafts is an explicit separate action.
      sleep([expires - Time.now.to_i + 1, 0].max)
      check(!recover.call(false).key?("Draft 4"), "Expired draft returned")
      check(rows_by_subject.call.key?("Draft 4"), "Native editable draft was removed")
      dropped, approval = store.call.prune
      check(dropped.zero?, "Prune erased a deadline marker")
      check(store.call.prune(apply: approval).first.zero?, "Prune commit erased a deadline marker")
      check(!recover.call(false).key?("Draft 4"), "Prune resurrected an expired draft")
      drafts = native_rows.call
      dropped, approval = store.call.remove_drafts(owner: writer)
      check(dropped == 5 && sealed.call.size == 6, "Forget trial removed the wrong metadata")
      check(store.call.remove_drafts(owner: writer, apply: approval).first == 5, "Forget commit omitted or overreached")
      check(sealed.call.map { |row| row["member"] } == [other] && native_rows.call == drafts, "Forget removed another owner or native writing")
      puts "#{engine}: encrypted deadline, opt-out, earlier native cutoff, stale and deleted rows, prune and scoped forget passed"
    end
  end
ensure
  connection.close
  admin.query("DROP DATABASE #{schema}")
  admin.close
end
