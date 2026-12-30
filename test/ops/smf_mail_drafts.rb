#!/usr/bin/env ruby
# Use only a newly initialized disposable SMF 2.1 installer schema.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/smf_mail_drafts"

abort "Set DISPOSABLE_TEST=yes for a synthetic SMF 2.1 clone" unless ENV["DISPOSABLE_TEST"] == "yes"
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))


def check(value, message)
  raise message unless value
end

begin
  check(db.query("SELECT value FROM {prefix}settings WHERE variable='smfVersion'").rows.dig(0, 0).start_with?("2.1."), "Expected SMF 2.1 schema")
  check(db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]], "Use empty synthetic members")
  check(db.query("SELECT COUNT(*) FROM {prefix}user_drafts").rows == [[0]], "Use empty native drafts")
  db.require_transactional!(%w[members personal_messages pm_recipients user_drafts settings])
  db.snapshot(write: true, commit: false) do
    db.query("UPDATE {prefix}settings SET value='7' WHERE variable='drafts_keep_days'")
    db.query("UPDATE {prefix}settings SET value='1' WHERE variable='drafts_pm_enabled'")
    accounts = BoardMove::NativeAccounts.new(db, "smf21", "smf-draft-fixture")
    %w[Alice Bob Clare Dave].each_with_index do |member, index|
      accounts.add({ "id" => index + 1, "name" => member, "time" => Time.now.to_i - 60 })
    end
    alice, bob, clare, dave = accounts.ids.values_at(1, 2, 3, 4)
    stamp = Time.now.to_i - 300
    replied = db.insert("personal_messages", id_member_from: alice, deleted_by_sender: 0, msgtime: stamp - 5,
      subject: "Original", body: "Synthetic retained PM")
    db.insert("pm_recipients", id_pm: replied, id_member: bob, deleted: 0, is_read: 1)
    db.insert("pm_recipients", id_pm: replied, id_member: dave, deleted: 1, is_read: 0)
    native_mail = -> { %w[personal_messages pm_recipients].map { |table| db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0) } }
    initial_mail = native_mail.call
    initial_counters = db.query("SELECT id_member,instant_messages,unread_messages FROM {prefix}members ORDER BY id_member").rows
    adapter = BoardMove::SmfMailDrafts.new(db, "smf21")
    issues = []
    report = ->(kind, id, reason) { issues << [kind, id, reason] }
    original = { "id" => 901, "member" => bob, "time" => stamp, "subject" => "Café & <trip>",
      "body" => "Private [b]draft[/b] & <proof>\nPath \\notes and literal &lt;br&gt;", "to" => [alice], "bcc" => [clare], "reply" => replied }
    check(adapter.write(original, issue: report), "Native draft write omitted")
    stored = db.query("SELECT id_draft,id_member,type,id_topic,id_board,id_reply,subject,body,to_list FROM {prefix}user_drafts ORDER BY id_draft").rows.first
    first_id = stored.fetch(0)
    check(stored[1, 5] == [bob, 1, 0, 0, replied], "Native draft ownership or reply mismatch")
    check(stored[6] == "Café &amp; &lt;trip&gt;" && stored[7].include?("&lt;proof&gt;<br>Path \\\\notes") &&
      JSON.parse(stored[8]) == { "to" => [alice], "bcc" => [clare] }, "Native draft escaping or address storage changed")

    empty = original.merge("id" => 902, "subject" => "Subject only", "body" => "", "to" => [], "bcc" => []).except("reply")
    check(adapter.write(empty, issue: report), "Draft without addresses/body omitted")
    shorter = original.merge("id" => 903, "subject" => "Review earlier expiry", "imported_until" => stamp + 3600)
    check(adapter.write(shorter, issue: report), "Native expiry warning prevented safe retained draft")
    check(issues.any? { |kind, id, reason| kind == "mail_draft" && id == 903 && reason.include?("retention differs") }, "Native expiry mismatch was not reviewed")
    sent_reply = original.merge("id" => 904, "member" => alice, "subject" => "Sent-only reply")
    check(adapter.write(sent_reply, issue: report), "Sent-only reply should retain private draft")
    check(issues.any? { |kind, id, reason| kind == "mail_draft" && id == 904 && reason.include?("reply unavailable") }, "Lost reply was not reviewed")

    invalid = {
      905 => original.merge("subject" => "x" * 101),
      906 => original.merge("subject" => "<" * 100),
      907 => original.merge("body" => "<" * 20_000),
      908 => original.merge("to" => (100...300).to_a, "bcc" => []),
      909 => original.merge("body" => "[html]<b>unsafe fixture</b>[/html]"),
      910 => original.merge("time" => stamp - 8 * 86_400),
      911 => original.merge("imported_until" => stamp - 1),
      912 => original.merge("time" => stamp + 86_400),
      913 => original.merge("to" => [bob, bob]),
      914 => original.merge("to" => [9_000_000])
    }
    invalid.each do |id, row|
      check(!adapter.write(row.merge("id" => id), issue: report), "Unrepresentable draft accepted")
      check(issues.any? { |kind, original_id, _| kind == "mail_draft" && original_id == id }, "Missing omission issue")
    end

    seed = { id_member: alice, type: 1, poster_time: stamp, subject: "Native fixture", body: "Stored &amp; private<br>line", to_list: "", id_reply: 0 }
    sparse = db.insert("user_drafts", **seed.merge(subject: "Sparse address list", to_list: JSON.generate("to" => { "0" => bob.to_s, "2" => "9000000", "3" => "" }, "bcc" => [bob, clare])))
    malformed = db.insert("user_drafts", **seed.merge(subject: "Damaged address list", to_list: '{"to":['))
    expired = db.insert("user_drafts", **seed.merge(subject: "Expired draft", poster_time: stamp - 8 * 86_400))
    future = db.insert("user_drafts", **seed.merge(subject: "Future draft", poster_time: stamp + 86_400))
    foreign = db.insert("user_drafts", **seed.merge(subject: "Missing owner", id_member: 9_000_000))
    lost_reply = db.insert("user_drafts", **seed.merge(subject: "Deleted native reply", id_member: dave, id_reply: replied))
    forum_draft = db.insert("user_drafts", **seed.merge(subject: "Forum draft", type: 0))

    rows = []
    adapter.read(members: accounts.ids.values, issue: report) { |row| rows << row }
    own = rows.find { |row| row["id"] == first_id }
    check(own == original.merge("id" => first_id, "imported_until" => stamp + 7 * 86_400), "Exact raw draft text, native expiry, ownership, addresses or reply lost")
    by_subject = rows.to_h { |row| [row["subject"], row] }
    check(by_subject.fetch("Subject only").values_at("to", "bcc", "body") == [[], [], ""], "Unaddressed draft changed")
    check(by_subject.fetch("Sparse address list").values_at("to", "bcc") == [[], [bob, clare]], "Missing or ambiguous address was exposed")
    check(by_subject.fetch("Damaged address list").values_at("to", "bcc") == [[], []], "Malformed recipient list was guessed")
    check(!by_subject.fetch("Deleted native reply").key?("reply") && !by_subject.fetch("Sent-only reply").key?("reply"), "Lost private reply was restored")
    check(rows.none? { |row| [expired, future, foreign, forum_draft].include?(row["id"]) }, "Expired, invalid or forum draft returned")
    [sparse, malformed, expired, future, foreign, lost_reply].each do |id|
      check(issues.any? { |kind, original_id, _| kind == "mail_draft" && original_id == id }, "Missing native omission issue")
    end
    check(issues.none? { |_, _, reason| reason.match?(/Café|9000000|unsafe fixture|Private \[b\]/) }, "Issue disclosed draft text or addresses")
    check(native_mail.call == initial_mail, "Draft created delivery rows")
    check(db.query("SELECT id_member,instant_messages,unread_messages FROM {prefix}members ORDER BY id_member").rows == initial_counters, "Draft changed inbox counters")
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}user_drafts").rows == [[0]], "Rolled-back draft left native rows")
  check(db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]], "Fixture left native accounts")
  puts "SMF 2.1 stock private drafts: owner/addresses/text/reply/expiry, no delivery, malformed/oversize omissions and rollback passed"
ensure
  connection.close
end
