#!/usr/bin/env ruby
require_relative "mail_fixture"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move/phpbb_mail"
require "set"

engine = ARGV.fetch(0)
abort "Use a phpBB profile" unless engine.start_with?("phpbb")

def seed_message(db, engine, sender, subject, to, bcc, body: "Retained test text")
  text = CGI.escapeHTML(body)
  text = "<t>#{text}</t>" if %w[phpbb32 phpbb33].include?(engine)
  db.insert("privmsgs", author_id: sender, message_time: Time.now.to_i - 60, message_subject: CGI.escapeHTML(subject),
    message_text: text, to_address: to, bcc_address: bcc, enable_bbcode: 0, enable_smilies: 0, enable_magic_url: 0)
end

def seed_copy(db, id, sender, member, folder, unread: 0, deleted: 0)
  db.insert("privmsgs_to", msg_id: id, author_id: sender, user_id: member, folder_id: folder,
    pm_unread: unread, pm_deleted: deleted, pm_new: [-4, -3].include?(folder) ? 1 : 0)
end

MailFixture.run(engine) do |db, ids, _result|
  alice, bob, clare, dave = ids.values_at(1, 2, 3, 4)
  messages = db.query("SELECT msg_id,message_subject,to_address,bcc_address FROM {prefix}privmsgs WHERE author_id=#{alice} ORDER BY msg_id").rows
  expected = {
    "Club 1" => ["u_#{bob}:u_#{clare}", "u_#{dave}", [[alice, -1, 0], [bob, 0, 1], [clare, 0, 0], [dave, 0, 1]]],
    "Club 2" => ["u_#{bob}", "", [[bob, 0, 1]]],
    "Club 3" => ["u_#{clare}", "", [[alice, -1, 0]]],
    "Club 4" => ["u_#{bob}", "u_#{dave}", [[alice, -1, 0], [bob, 0, 0]]]
  }
  raise "Expected four physical message headers" unless messages.size == expected.size
  messages.each do |id, subject, to, bcc|
    expected_to, expected_bcc, expected_copies = expected.fetch(subject)
    raise "Header or BCC changed" unless [to, bcc] == [expected_to, expected_bcc]
    copies = db.query("SELECT user_id,folder_id,pm_unread,pm_deleted,pm_new FROM {prefix}privmsgs_to WHERE msg_id=#{id}").rows
    raise "Unexpected mailbox access for #{subject}" unless copies.map { |row| row.first(3) }.sort == expected_copies.sort
    raise "Deleted or pending tombstone was published" unless copies.all? { |row| row.last(2) == [0, 0] }
  end
  counters = db.query("SELECT user_id,user_unread_privmsg,user_new_privmsg FROM {prefix}users WHERE user_id IN (#{ids.values.join(',')})").rows.to_h do |member, unread, new|
    [member, [unread, new]]
  end
  raise "Unread counters do not match retained copies" unless counters == { alice => [0, 0], bob => [2, 0], clare => [0, 0], dave => [1, 0] }

  # Exercise native source edge cases in a rollback transaction. Keep the
  # committed four messages clean for the final CLI read and browser checks.
  db.snapshot(write: true, commit: false) do
    withheld = seed_message(db, engine, alice, "Withheld copies", "u_#{bob}:u_#{clare}:u_#{dave}", "")
    seed_copy(db, withheld, alice, alice, -1)
    seed_copy(db, withheld, alice, bob, -3, unread: 1)
    seed_copy(db, withheld, alice, clare, -4, unread: 1)
    seed_copy(db, withheld, alice, dave, 0)
    recalled = seed_message(db, engine, alice, "Recalled", "u_#{bob}", "", body: "Deleted body that must stay out")
    seed_copy(db, recalled, alice, bob, 0, unread: 1, deleted: 1)
    group = seed_message(db, engine, alice, "Group header", "g_99", "")
    seed_copy(db, group, alice, bob, 0)
    unknown = seed_message(db, engine, alice, "Unavailable address", "u_#{bob}:u_999999", "")
    seed_copy(db, unknown, alice, alice, -1)
    seed_copy(db, unknown, alice, bob, 0)
    own = seed_message(db, engine, alice, "Self address", "u_#{alice}", "")
    seed_copy(db, own, alice, alice, -1)
    seed_copy(db, own, alice, alice, 0, unread: 1)
    ambiguous = seed_message(db, engine, alice, "Ambiguous self address", "u_#{alice}", "")
    seed_copy(db, ambiguous, alice, alice, 0)

    source = BoardTransfer::Source.new(db, engine)
    issues = []
    callback = ->(kind, id, reason) { issues << [kind, id, reason] }
    rows = BoardMove::PhpbbMail.new(db, engine).read(members: ids.values.to_set,
      decode: source.method(:decode), plain: source.method(:plain_text), issue: callback).to_a
    by_id = rows.to_h { |row| [row.fetch("id"), row] }
    kept = by_id.fetch(withheld).fetch("recipients").to_h { |copy| [copy.fetch("member"), copy.values_at("kept", "read")] }
    raise "Withheld mail copy became accessible" unless by_id.fetch(withheld)["sent"] && kept == { bob => [false, false], clare => [false, false], dave => [true, true] }
    raise "Recalled, group-addressed or ambiguous self-addressed mail disclosed" if [recalled, group, ambiguous].any? { |id| by_id.key?(id) }
    raise "Unavailable user was recreated as a recipient" unless by_id.fetch(unknown).fetch("recipients").map { |copy| copy.fetch("member") } == [bob]
    self_copy = by_id.fetch(own)
    raise "Distinguishable self-addressed copies lost" unless self_copy["sent"] && self_copy.fetch("recipients") == [
      { "member" => alice, "blind" => false, "kept" => true, "read" => false }
    ]
    [withheld, recalled, group, unknown, ambiguous].each do |id|
      raise "Missing explanation for omitted metadata" unless issues.any? { |_, issue_id, _| issue_id == id }
    end

    before = db.query("SELECT COUNT(*) FROM {prefix}privmsgs").rows.dig(0, 0)
    unsupported = { "id" => 123, "sender" => alice, "sent" => false, "time" => Time.now.to_i,
      "body" => "Ambiguous self-addressed incoming message", "recipients" => [
        { "member" => alice, "blind" => false, "kept" => true, "read" => true }
      ] }
    written = BoardMove::PhpbbMail.new(db, engine).write(unsupported, subject: "No copy", issue: callback)
    raise "Ambiguous self-addressed read copy should not be written" if written
    raise "Omitted mail left native content behind" unless db.query("SELECT COUNT(*) FROM {prefix}privmsgs").rows.dig(0, 0) == before
  end
end
