#!/usr/bin/env ruby
# Native private-label fixture on a fresh isolated SMF 2.0 or 2.1 installation.
require_relative "mail_fixture"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move/smf_mail"

engine = ARGV.fetch(0)
abort "Use smf20 or smf21" unless %w[smf20 smf21].include?(engine)


def check(value, message)
  raise message unless value
end

MailFixture.run(engine) do |db, ids|
  legacy = engine == "smf20"
  mail = BoardMove::SmfMail.new(db, engine)
  source = BoardTransfer::Source.new(db, engine)
  issues = []
  report = ->(kind, id, reason) { issues << [kind, id, reason] }
  alice, bob, clare, dave = ids.values_at(1, 2, 3, 4)
  stamp = Time.now.to_i - 60
  sender = { "sender" => alice, "sent" => true, "time" => stamp, "body" => "Private synthetic label fixture" }
  delivery = ->(member, **extra) { MailFixture.recipient(member, read: true).merge(extra.transform_keys(&:to_s)) }
  messages = {}
  write = lambda do |id, subject, copies, **extra|
    row = sender.merge("id" => id, "recipients" => copies, **extra.transform_keys(&:to_s))
    check(mail.write(row, subject: subject, issue: report), "Native labeled fixture write omitted")
    messages[subject] = db.query("SELECT id_pm FROM {prefix}personal_messages WHERE id_member_from=#{alice} ORDER BY id_pm DESC LIMIT 1").rows.dig(0, 0)
  end

  # Commit additional synthetic mail for optional real application review.
  # The independent fixture below verifies rollback and malformed metadata.
  db.snapshot(write: true, commit: true) do
    write.call(201, "Label archive", [delivery.call(bob, labels: ["Travel & café", "Books, notes", "Own 'quote'"],
      inbox: false, replied: true, forwarded: true, forwarded_message: true)], sent_labels: ["Sender only"])
    write.call(202, "Label and inbox", [delivery.call(bob, labels: ["Travel & café"], replied: true)])
    write.call(203, "Label other owner", [delivery.call(clare, labels: ["Travel & café"], inbox: false)])
    write.call(204, "Label BCC", [delivery.call(bob, labels: ["Bob only"], inbox: false),
      delivery.call(dave, blind: true, labels: ["Blind only"], inbox: false, replied: true),
      delivery.call(clare, kept: false, blind: true, labels: ["Lost metadata"], inbox: false, replied: true)])
    write.call(205, "Label overflow", [delivery.call(bob, labels: ["X" * 31], inbox: false)])
    write.call(206, "Label reply unread", [delivery.call(bob, read: false, replied: true)])
    # The standalone adapter doesn't update counters; reproduce the native
    # target's aggregate across existing retained deliveries for app display.
    ids.values.each do |member|
      total, unread = db.query("SELECT COUNT(*), COALESCE(SUM((is_read & 1)=0),0) FROM {prefix}pm_recipients WHERE id_member=#{member} AND deleted=0").rows.first
      db.update("members", "id_member", member, instant_messages: total, unread_messages: unread.to_i)
    end
  end

  read = lambda do
    rows = {}
    mail.read(members: ids.values, decode: source.method(:decode), plain: source.method(:plain_text), issue: report) do |row|
      rows[row["subject"]] = row
    end
    rows
  end
  records = read.call
  expected = { "member" => bob, "blind" => false, "kept" => true, "read" => true, "replied" => true,
    "labels" => ["Travel & café", "Books, notes", "Own 'quote'"], "inbox" => false }
  check(records.fetch("Label archive").fetch("recipients") == [expected], "Archived label names/encoding/status or placement changed")
  check(!records.fetch("Label archive").key?("sent_labels"), "Invented native sent labels")
  check(records.fetch("Label and inbox").fetch("recipients") == [expected.except("inbox").merge("labels" => ["Travel & café"])], "Inbox plus label changed")
  check(records.fetch("Label other owner").fetch("recipients") == [delivery.call(clare, labels: ["Travel & café"], inbox: false)], "Identical label names crossed owners")
  bcc = records.fetch("Label BCC").fetch("recipients").to_h { |copy| [copy.fetch("member"), copy] }
  bob_copy = delivery.call(bob)
  dave_copy = delivery.call(dave, blind: true, replied: true)
  if legacy
    bob_copy.merge!("labels" => ["Bob only"], "inbox" => false)
    dave_copy.merge!("labels" => ["Blind only"], "inbox" => false)
  else
    check(issues.any? { |_, id, reason| id == 204 && reason.include?("multi-recipient") }, "No SMF21 privacy omission")
  end
  check(bcc.values_at(bob, dave, clare) == [bob_copy, dave_copy, delivery.call(clare, blind: true, kept: false, read: false)], "BCC or lost-copy metadata changed")
  check(records.fetch("Label overflow").fetch("recipients") == [delivery.call(bob)], "Oversized label was truncated or lost the copy")
  check(records.fetch("Label reply unread").fetch("recipients") == [delivery.call(bob, read: false, replied: true)], "Read/replied bits conflated")
  check(issues.any? { |_, id, reason| id == 205 && reason.include?("capacity") }, "Missing oversized label issue")
  check(issues.any? { |_, id, reason| id == 201 && reason.include?("sent labels") } && issues.any? { |_, id, reason| id == 201 && reason.include?("forwarded") }, "Unsupported native metadata omission not reviewed")
  check(issues.none? { |_, _, reason| reason.match?(/Sender only|Lost metadata|Blind only|Bob only/) }, "Issue disclosed private label names")

  if legacy
    names = db.query("SELECT message_labels FROM {prefix}members WHERE id_member=#{bob}").rows.dig(0, 0).split(",")
    check(names.count("Travel &amp; café") == 1 && names.include?("Books&#044; notes") && names.include?("Own &#39;quote&#39;"), "Incorrect native escaped label definitions")
    check(db.query("SELECT labels FROM {prefix}pm_recipients WHERE id_pm=#{messages.fetch('Label archive')}").rows == [["0,1,2"]], "Native archive index placement changed")
  else
    native = db.query("SELECT l.id_member,l.name FROM {prefix}pm_labels l JOIN {prefix}pm_labeled_messages p ON p.id_label=l.id_label WHERE p.id_pm=#{messages.fetch('Label BCC')}").rows
    check(native.empty?, "Unsafe native multi-recipient labels created")
    labels = db.query("SELECT id_member,name FROM {prefix}pm_labels WHERE name='Travel &amp; café' ORDER BY id_member").rows
    check(labels == [[bob, "Travel &amp; café"], [clare, "Travel &amp; café"]], "Per-user definition reuse failed")
  end

  db.snapshot(write: true, commit: false) do
    if legacy
      list = (0...32).map { |i| "Label#{i}" }
      db.update("members", "id_member", dave, message_labels: list.join(","))
      write.call(207, "Native list overflow", [delivery.call(dave, labels: list, inbox: false)])
      check(read.call.fetch("Native list overflow").fetch("recipients") == [delivery.call(dave)], "Oversized native label index sequence truncated")
      check(issues.any? { |_, id, reason| id == 207 && reason.include?("assignment exceeds") }, "Missing native index-list capacity issue")
    else
      # Simulate an existing source board which already contains multi-label
      # metadata, including a stale mapping for a deleted/foreign recipient.
      # Read must recover only the live owner's custom label and reply bit.
      pm = messages.fetch("Label BCC")
      [[bob, "Bob source"], [dave, "Blind source"], [clare, "Lost source"], [alice, "Foreign source"]].each do |owner, name|
        label = db.insert("pm_labels", id_member: owner, name: name)
        db.insert("pm_labeled_messages", id_label: label, id_pm: pm)
      end
      db.query("UPDATE {prefix}pm_recipients SET in_inbox=0 WHERE id_pm=#{pm}")
      copies = read.call.fetch("Label BCC").fetch("recipients").to_h { |copy| [copy.fetch("member"), copy] }
      check(copies[bob]["labels"] == ["Bob source"] && copies[bob]["inbox"] == false && copies[dave]["labels"] == ["Blind source"] &&
        copies[dave]["inbox"] == false && !copies[clare].key?("labels") && !copies[clare].key?("inbox"), "Native source label ownership or tombstone exclusion failed")
      check(!read.call.fetch("Label BCC").key?("sent_labels"), "Foreign/sender label leaked")
    end
  end
  puts "#{engine}: label ownership, escaped text, inbox/archive, read/reply mask, omissions and retained-copy isolation passed"
end
