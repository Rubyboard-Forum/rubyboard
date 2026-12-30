#!/usr/bin/env ruby
require_relative "mail_fixture"
require_relative "../../lib/board_move/mybb_mail"
require "set"

engine = ARGV.fetch(0)
abort "Use mybb18" unless engine == "mybb18"
Address = BoardMove::MybbMail::AddressList

# Pure parser checks work without trusting PHP serialization or executing it.
raise "Numeric strings lost" unless Address.parse('a:2:{s:2:"to";a:2:{i:0;s:1:"2";i:1;i:3;}s:3:"bcc";a:1:{i:0;s:1:"4";}}', fallback: 0) == [[2, 3], [4]]
raise "Wrong serialized order" unless Address.parse('a:2:{s:3:"bcc";a:1:{i:0;i:4;}s:2:"to";a:1:{i:0;i:2;}}', fallback: 0) == [[2], [4]]
raise "Legacy address fallback lost" unless Address.parse("", fallback: 2) == [[2], []]
[
  'O:8:"stdClass":0:{}', 'a:1:{s:2:"to";a:1:{i:0;R:1;}}', 'a:1:{s:2:"to";a:4097:{}}',
  'a:1:{s:2:"to";a:1:{i:0;s:2:"2";}}', 'a:1:{s:2:"to";a:2:{i:0;i:2;i:1;i:2;}}',
  'a:2:{s:2:"to";a:1:{i:0;i:2;}s:3:"bcc";a:1:{i:0;i:2;}}', 'a:1:{s:2:"to";a:1:{i:0;i:2;}}tail',
  'a:1:{s:3:"bcc";a:1:{i:0;i:4;}}'
].each { |value| raise "Accepted invalid serialized addressing" if Address.parse(value, fallback: 2) }

MailFixture.run(engine) do |db, ids, _result|
  alice, bob, clare, dave = (1..4).map { |id| ids.fetch(id) }
  native = db.query("SELECT subject,uid,fromid,toid,folder,status,recipients,message,smilieoff,includesig,receipt FROM {prefix}privatemessages WHERE subject LIKE 'Club %' ORDER BY pmid").rows
  by_subject = native.group_by(&:first)
  expected_copies = {
    "Club 1" => [[alice, 2, 1], [bob, 1, 0], [clare, 1, 1], [dave, 1, 0]],
    "Club 2" => [[bob, 1, 0]], "Club 3" => [[alice, 2, 1]], "Club 4" => [[alice, 2, 1], [bob, 1, 1]]
  }
  expected_copies.each do |subject, wanted|
    rows = by_subject.fetch(subject)
    raise "Copy ownership or read state changed" unless rows.map { |row| row.values_at(1, 4, 5) }.sort == wanted.sort
    rows.each do |_, owner, sender, toid, folder, _, serialized, body, smilieoff, includesig, receipt|
      raise "Sender changed" unless sender == alice
      raise "Mail enables signature, smileys, or tracking" unless smilieoff == 1 && includesig == 0 && receipt == 0
      raise "Ampersand escaped incorrectly" unless body.include?("&#38;")
      public_to, hidden = Address.parse(serialized, fallback: toid)
      expected_public, expected_blind = case subject
      when "Club 1" then [[bob, clare], [dave]]
      when "Club 2" then [[bob], []]
      when "Club 3" then [[clare], []]
      when "Club 4" then [[bob], [dave]]
      end
      raise "Public header changed" unless public_to == expected_public.sort
      allowed_blind = folder == 2 ? expected_blind : (expected_blind.include?(owner) ? [owner] : [])
      raise "BCC address disclosed to the wrong mailbox" unless hidden == allowed_blind.sort
    end
  end
  counters = db.query("SELECT uid,totalpms,unreadpms FROM {prefix}users WHERE uid IN (#{ids.values.join(',')})").rows.to_h { |id, total, unread| [id, [total, unread]] }
  raise "Counters count deleted or hidden copies" unless counters == { alice => [3,0], bob => [3,2], clare => [1,0], dave => [1,1] }
  folders = db.query("SELECT pmfolders FROM {prefix}users WHERE uid IN (#{ids.values.join(',')})").rows.flatten
  raise "Native inbox and sent folders unavailable" unless folders.size == 4 && folders.all? { |value| value == '0**$%%$1**$%%$2**$%%$3**$%%$4**' }

  adapter = BoardMove::MybbMail.new(db, engine)
  issues = []
  note = ->(kind, id, reason) { issues << [kind, id, reason] }
  stamp = Time.now.to_i - 10
  text = "Literal [img]https://example.invalid/a[/img] <script>no</script> & &#91; and café\r\nNext line."
  message = { "id" => 9100, "sender" => alice, "sent" => true, "time" => stamp, "body" => text,
    "recipients" => [{ "member" => bob, "blind" => false, "kept" => true, "read" => false }] }
  raise "Plain body was omitted" unless adapter.write(message, subject: "Literal metadata", issue: note)
  raw = db.query("SELECT message FROM {prefix}privatemessages WHERE subject='Literal metadata'").rows.flatten.uniq
  raise "Active syntax reached native parser" unless raw.one? && !raw.first.match?(/[<>\[\]:\/@.\r]/)
  before = db.query("SELECT COUNT(*) FROM {prefix}privatemessages").rows.dig(0,0)
  blind_only = message.merge("id" => 9101, "recipients" => [{ "member" => dave, "blind" => true, "kept" => true, "read" => false }])
  raise "BCC-only mail changed to public" if adapter.write(blind_only, subject: "Blind only", issue: note)
  raise "Oversized body reached native storage" if adapter.write(message.merge("id" => 9102, "body" => "x" * 70_000), subject: "Oversized", issue: note)
  raise "Failed write created a copy" unless db.query("SELECT COUNT(*) FROM {prefix}privatemessages").rows.dig(0,0) == before

  # Seed native historical edge cases without PHP execution.
  insert = ->(subject, owner, toid, folder, status, serialized, body = "Older body") do
    db.insert("privatemessages", uid: owner, fromid: alice, toid: toid, folder: folder, dateline: stamp,
      status: status, recipients: serialized, subject: subject, message: body)
  end
  both = Address.dump([bob], [dave])
  insert.call("Old archive", bob, bob, 5, 1, both)
  insert.call("Old archive", dave, dave, 4, 0, both)
  draft_id = insert.call("Old draft", alice, bob, 3, 0, Address.dump([bob], []))
  invalid_id = insert.call("Malformed envelope", bob, bob, 1, 0, 'O:8:"stdClass":0:{}')
  insert.call("Duplicate sends", alice, bob, 2, 1, Address.dump([bob], []))
  2.times { insert.call("Duplicate sends", bob, bob, 1, 0, Address.dump([bob], [])) }
  insert.call("Self mail", alice, alice, 2, 1, Address.dump([alice], []))
  insert.call("Self mail", alice, alice, 1, 0, Address.dump([alice], []))
  ambiguous_id = insert.call("Ambiguous self mail", alice, alice, 6, 1, Address.dump([alice], []))

  records = []
  adapter.read(members: ids.values.to_set, decode: ->(value) { value }, plain: ->(value, _) { value }, issue: note) { |row| records << row }
  by_name = records.group_by { |row| row["subject"] }
  raise "Body text did not round trip" unless by_name.fetch("Literal metadata").first.fetch("body") == text
  archived = by_name.fetch("Old archive").first
  raise "Deleted blind copy recreated or custom folder discarded" unless !archived["sent"] && archived["recipients"] == [
    { "member" => bob, "blind" => false, "kept" => true, "read" => true },
    { "member" => dave, "blind" => true, "kept" => false, "read" => false }
  ]
  duplicate = by_name.fetch("Duplicate sends")
  raise "Duplicate sends conflated" unless duplicate.size == 3 && duplicate.count { |row| row["sent"] } == 1 && duplicate.sum { |row| row["recipients"].count { |copy| copy["kept"] } } == 2
  self_mail = by_name.fetch("Self mail").first
  raise "Self mail did not retain both distinct copies" unless self_mail["sent"] && self_mail["recipients"] == [{ "member" => alice, "blind" => false, "kept" => true, "read" => false }]
  raise "Excluded copies reappeared" if ["Old draft", "Malformed envelope", "Ambiguous self mail"].any? { |name| by_name.key?(name) }
  raise "No explicit omitted-copy issue" unless [9101, 9102, draft_id, invalid_id, ambiguous_id].all? { |id| issues.any? { |_, reported, _| reported == id } }
end
