#!/usr/bin/env ruby
# Complete private package trial, commit and read-back with folder metadata.
require_relative "mail_fixture"
require "trilogy"
require_relative "../../lib/board_transfer/database"

engine = ARGV.fetch(0)
abort "Use a fresh disposable SMF installation" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21].include?(engine)


def check(value, message)
  raise message unless value
end

legacy = engine == "smf20"
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))
begin
  Dir.mktmpdir("smf-mail-labels-move") do |dir|
    root = Pathname.new(dir).realpath
    input, returned = %w[input output].map { |name| root.join(name).tap { |path| path.mkdir(0o700) } }
    stamp = Time.now.to_i - 60
    package = BoardMove::Package.new(input)
    package.write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "rubyboard")
        writer.add("forum", id: 1, name: "Private mailbox fixture")
        writer.add("topic", id: 1, title: "Synthetic topic", pinned: false, locked: false)
        writer.add("post", id: 1, author: 1, name: "LabelSender", time: stamp, body: "Synthetic post")
        writer.finish
      end
      out.add("section", id: 1, name: "Mailbox label fixture", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[LabelSender LabelReader LabelBlind].each_with_index do |member, index|
        out.add("member", id: index + 1, name: member, signature: "", status: "active", time: stamp)
      end
      out.add("mail_item", id: 1, sender: 1, sent: true, time: stamp, subject: "Move labeled", body: "Private archive", sent_labels: ["Sent label"],
        recipients: [MailFixture.recipient(2, read: true).merge("labels" => ["Research & café", "Notes, travel", "Path \\ archive", "a\u2028b"], "inbox" => false, "replied" => true, "forwarded_message" => true)])
      out.add("mail_item", id: 2, sender: 1, sent: true, time: stamp, subject: "Move BCC labeled", body: "Private BCC archive",
        recipients: [MailFixture.recipient(2, read: true).merge("labels" => ["To label"]), MailFixture.recipient(3, blind: true).merge("labels" => ["Bcc label"], "inbox" => false, "replied" => true)])
      out.add("message", id: 3, sender: 2, recipient: 1, time: stamp, subject: "Move ordinary", body: "Private ordinary", read: true)
    end
    count = -> do
      tables = %w[members personal_messages pm_recipients]
      tables += %w[pm_labels pm_labeled_messages] unless legacy
      tables.to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0)] }
    end
    original = count.call
    trial = MailFixture.invoke(engine, "write", input)
    check(count.call == original, "Trial left mail or native labels behind")
    digest = trial[/APPLY=([0-9a-f]{64})/, 1] or raise "Missing trial digest"
    check(trial.include?("sent labels") && trial.include?("forwarded status"), "Unsupported native labels/status not reviewed")
    check(trial.include?("multi-recipient") == !legacy, "Native multi-recipient privacy warning missing or spurious")
    receipt = root.join("receipt.jsonl")
    MailFixture.invoke(engine, "write", input, apply: digest, receipt: receipt)
    map = receipt.readlines.map { |line| JSON.parse(line) }.filter_map do |row|
      [row["source"], row["destination"]] if row["kind"] == "member"
    end.to_h
    check(map.size == 3, "Incomplete member receipt")
    label_storage = if legacy
      db.query("SELECT message_labels FROM {prefix}members WHERE id_member=#{map.fetch(2)}").rows.flatten.join(",")
    else
      db.query("SELECT name FROM {prefix}pm_labels WHERE id_member=#{map.fetch(2)}").rows.flatten.join(",")
    end
    check(label_storage.include?("Path &#092; archive") && label_storage.include?("a&#8232;b"), "Unsafe label text in native script context")
    MailFixture.invoke(engine, "read", returned)
    messages = {}
    BoardMove::Package.new(returned).each do |row|
      messages[row["subject"]] = row if %w[mail_item message].include?(row["type"]) && row["subject"].to_s.start_with?("Move ")
    end
    check(messages.size == 3, "Native return lost labeled or ordinary message")
    single = messages.fetch("Move labeled")
    check(single["type"] == "mail_item" && single["sender"] == map.fetch(1) && single["sent"] && !single.key?("sent_labels") &&
      single["recipients"] == [MailFixture.recipient(map.fetch(2), read: true).merge("labels" => ["Research & café", "Notes, travel", "Path \\ archive", "a\u2028b"], "inbox" => false, "replied" => true)], "Labeled direct mail reduced to ordinary or metadata changed")
    multi = messages.fetch("Move BCC labeled")
    copies = [MailFixture.recipient(map.fetch(2), read: true), MailFixture.recipient(map.fetch(3), blind: true).merge("replied" => true)]
    if legacy
      copies[0]["labels"] = ["To label"]
      copies[1].merge!("labels" => ["Bcc label"], "inbox" => false)
    end
    check(multi["type"] == "mail_item" && multi["recipients"] == copies, "Native return altered BCC metadata/placement")
    check(messages.fetch("Move ordinary").values_at("type", "sender", "recipient", "read") == ["message", map.fetch(2), map.fetch(1), true], "Ordinary mail compatibility changed")
    puts "#{engine}: complete label-aware private move, trial rollback and native read-back passed"
  end
ensure
  connection.close
end
