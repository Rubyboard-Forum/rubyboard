#!/usr/bin/env ruby
# Use a fresh disposable SMF 2.0 or 2.1 installer schema with media settings.
require_relative "mail_fixture"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move/smf_mail"

engine = ARGV.fetch(0)
abort "Use smf20 or smf21" unless %w[smf20 smf21].include?(engine)

MailFixture.run(engine) do |db, ids|
  native = db.query(<<~SQL).rows
    SELECT id_pm,id_member_from,deleted_by_sender,subject,id_pm_head
    FROM {prefix}personal_messages WHERE subject IN ('Club 1','Club 2','Club 3','Club 4') ORDER BY subject
  SQL
  raise "Expected all four native envelopes" unless native.size == 4
  expected = MailFixture.examples(0)
  native.zip(expected).each do |(pm, sender, deleted, subject, head), row|
    unless [sender, deleted, subject, head] == [ids.fetch(1), row["sent"] ? 0 : 1, row["subject"], pm]
      raise "Sender copy or native conversation root changed"
    end
    rows = db.query(<<~SQL).rows
      SELECT id_member,bcc,deleted,is_read,is_new FROM {prefix}pm_recipients WHERE id_pm=#{pm} ORDER BY id_member
    SQL
    copies = row.fetch("recipients").map do |delivery|
      [ids.fetch(delivery["member"]), delivery["blind"] ? 1 : 0, delivery["kept"] ? 0 : 1, delivery["read"] ? 1 : 0, 0]
    end.sort
    raise "Recipient flags or native notifications changed" unless rows == copies
  end

  { 1 => [0, 0], 2 => [3, 2], 3 => [1, 0], 4 => [1, 1] }.each do |source, counts|
    actual = db.query("SELECT instant_messages,unread_messages FROM {prefix}members WHERE id_member=#{ids.fetch(source)}").rows.first
    raise "Native inbox/unread counters incorrect for member #{source}" unless actual == counts
  end

  # Exercise malformed and historical native source rows in a rollback; leave
  # the four active examples available for a browser privacy check afterwards.
  db.snapshot(write: true, commit: false) do
    mail = BoardMove::SmfMail.new(db, engine)
    source = BoardTransfer::Source.new(db, engine)
    issues = []
    report = ->(kind, id, reason) { issues << [kind, id, reason] }
    sender, recipient = ids.values_at(1, 2)
    now = Time.now.to_i - 60
    body = "Plain [b]private[/b] & <café>\nLine two"
    valid = { "id" => 999, "sender" => sender, "sent" => true, "time" => now, "body" => body,
      "recipients" => [{ "member" => recipient, "blind" => false, "kept" => true, "read" => true }] }
    raise "Direct mail write omitted" unless mail.write(valid, subject: "Native direct", issue: report)
    raise "Overlong native body accepted" if mail.write(valid.merge("id" => 1000, "body" => "<" * 20_000), subject: "Oversize", issue: report)
    raise "No destination issue for unrepresentable text" unless issues.any? { |kind, id, _| kind == "message" && id == 1000 }

    self_pm = db.insert("personal_messages", id_member_from: recipient, deleted_by_sender: 0, msgtime: now,
      body: "Self &amp; private", subject: "Native self", id_pm_head: native.first.first)
    fields = engine == "smf20" ? { labels: "3" } : { in_inbox: 0 }
    db.insert("pm_recipients", id_pm: self_pm, id_member: recipient, bcc: 0, deleted: 0, is_read: 3, **fields)
    removed = db.insert("personal_messages", id_member_from: sender, deleted_by_sender: 1, msgtime: now,
      body: "Fully deleted", subject: "Fully deleted")
    db.insert("pm_recipients", id_pm: removed, id_member: recipient, deleted: 1)
    missing = db.insert("personal_messages", id_member_from: sender, deleted_by_sender: 0, msgtime: now,
      body: "Unknown recipient", subject: "Unknown recipient")
    db.insert("pm_recipients", id_pm: missing, id_member: 9_000_000, deleted: 0)

    read = []
    mail.read(members: ids.values, decode: source.method(:decode), plain: source.method(:plain_text), issue: report) do |row|
      raise "Wrong native conversation root" if row["id"] == self_pm && mail.current_head != native.first.first
      read << row
    end
    direct = read.find { |row| row["subject"] == "Native direct" }
    raise "Direct text or addressing changed" unless direct && direct.except("id", "subject") == valid.except("id")
    own = read.find { |row| row["id"] == self_pm }
    raise "Native self-addressing or replied/read mask lost" unless own && own["sender"] == recipient && own["sent"] &&
      own["recipients"] == [{ "member" => recipient, "blind" => false, "kept" => true, "read" => true, "replied" => true }]
    raise "Fully deleted or invalid mail returned" if read.any? { |row| [removed, missing].include?(row["id"]) }
    raise "Missing fully deleted issue" unless issues.any? { |kind, id, reason| kind == "message" && id == removed && reason.include?("all copies deleted") }
    raise "Missing recipient issue" unless issues.any? { |kind, id, reason| kind == "message" && id == missing && reason.include?("missing account") }
    reasons = issues.filter_map { |kind, id, reason| reason if kind == "message_metadata" && id == self_pm }
    raise "Missing invalid folder metadata issue" unless reasons.any? { |reason| reason.include?("out-of-inbox") }
    raise "Replied bit still omitted" if reasons.any? { |reason| reason.include?("reply indicator") }
  end
  raise "Rollback left native PM rows" unless db.query("SELECT COUNT(*) FROM {prefix}personal_messages WHERE subject IN ('Native direct','Native self','Fully deleted','Unknown recipient','Oversize')").rows.first.first.zero?
end
