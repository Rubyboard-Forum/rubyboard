#!/usr/bin/env ruby
# MyBB duplicate-envelope rehearsal on freshly populated private databases. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa420 ruby test/ops/mybb_mail_collisions.rb
# APPDIR may point to a separate private copy of the proposed release.
require "json"
require "open3"
require "tmpdir"
require "pathname"
require "set"
require "securerandom"
require "trilogy"
app = Pathname.new(ENV.fetch("APPDIR", File.expand_path("../..", __dir__))).realpath
%w[board_transfer board_transfer/database board_move board_move/package board_transfer/source board_move/native_history].each do |library|
  require app.join("lib", library).to_s
end
cli = app.join("bin", "forum-move").to_s
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic profile schema templates" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
$stdout.sync = true

PEOPLE = %w[AliceFixture BobFixture ClareFixture DaveFixture EveFixture].freeze

def check(ok, error)
  raise error unless ok
end

def subject(id) = "Private title #{id} " + "ñ" * 130
def payload(id) = "Private file for #{id}".b

def package_fixture(path, stamp)
  common = { sender: 1, time: stamp, body: "Same synthetic body" }
  BoardMove::Package.new(path).write("rubyboard") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      writer = BoardTransfer::Writer.new(file, "rubyboard")
      writer.add("forum", id: 1, name: "Fixture board")
      writer.add("topic", id: 1, title: "Fixture topic", pinned: false, locked: false)
      writer.add("post", id: 1, author: 1, name: PEOPLE.first, time: stamp, body: "Synthetic public text")
      writer.finish
    end
    out.add("section", id: 1, name: "Fixture group", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    PEOPLE.each_with_index do |member, index|
      out.add("member", id: index + 1, name: member, signature: "", status: "active", time: stamp - 1_000)
    end
    # All four native letters have identical sender/time/To/subject/body.
    # Only the true envelopes have BCCs, longer titles and private files.
    [2, 1].each do |id|
      copies = [2, id + 2].map { |member| { member: member, blind: member != 2, kept: true, read: false } }
      out.add("mail_item", **common, id: id, subject: subject(id), sent: true, recipients: copies, imported_until: stamp + id * 3600)
      out.image("mail_file", payload(id), id: id, mail: id, time: stamp, name: "private-#{id}.bin", released: false)
    end
    [4, 3].each do |id|
      out.add("message", **common, id: id, subject: "Conversation", recipient: 2, read: false, imported_until: stamp + id * 3600)
    end
  end
end

def clone_fixture(db, conn, template, prefix)
  rows = conn.query("SELECT table_name FROM information_schema.tables WHERE table_schema='#{template}' AND table_type='BASE TABLE'").rows.flatten
  names = rows.filter_map { |name| name.delete_prefix(prefix) if name.start_with?(prefix) }.reject { |name| name.start_with?("rubyboard_") }
  names.each do |name|
    check(/\A[a-zA-Z0-9_]+\z/.match?(name), "Unexpected schema table name")
    db.query("CREATE TABLE {prefix}#{name} LIKE #{template}.#{prefix}#{name}")
    db.query("ALTER TABLE {prefix}#{name} ENGINE=InnoDB")
  end
  db.query("INSERT INTO {prefix}usergroups SELECT * FROM #{template}.#{prefix}usergroups WHERE gid<=7")
  db.query("INSERT INTO {prefix}settings SELECT * FROM #{template}.#{prefix}settings")
  db.query("UPDATE {prefix}settings SET value='./photos' WHERE name='uploadspath'")
  db.query("UPDATE {prefix}settings SET value='faces' WHERE name='avatardir'")
end

schema = "rb_collision_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  prefix = "check_"
  engine = "mybb18"
  clone_fixture(BoardTransfer::Database.new(connection, prefix), connection, template, "#{base}mybb_")
  Dir.mktmpdir("mybb-collision-") do |dir|
    root = Pathname.new(dir).realpath
    make_dir = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
    media, input = make_dir.call("media"), make_dir.call("input")
    %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
    key_file = root.join("history")
    BoardMove::HistoryCipher.generate(key_file)
    key = BoardMove::HistoryCipher.load!(key_file.to_s)
    stamp = Time.now.to_i - 120
    package_fixture(input, stamp)
    run = lambda do |action, path, apply: nil, reject: false|
      env = { "DB_NAME" => schema, "OFFLINE_COPY" => "yes", "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s,
        "HISTORY_KEY_FILE" => key_file.to_s, "APPLY" => apply, "PRESERVE_MAIL_FILES" => "yes" }
      output, error, status = Open3.capture3(env, cli, action, engine, path.to_s)
      check(!(output + error).match?(/Same synthetic body|Private title|Private file for|private-1\.bin/), "Review leaked private data")
      check(reject ? !status.success? && error.match?(/changed/i) : status.success?, "Native CLI #{action} failed: #{error}")
      output
    end
    run.call("prepare-history", key_file)
    db = BoardTransfer::Database.new(connection, prefix)
    seals = -> { db.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows }
    count = -> { db.query("SELECT COUNT(*) FROM {prefix}privatemessages").rows.first.first }
    empty = seals.call
    review = run.call("write", input)
    approval = review[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing trial approval")
    check(empty == seals.call && count.call.zero?, "Trial retained mail")
    run.call("write", input, apply: "0" * 64, reject: true)
    check(empty == seals.call && count.call.zero?, "Rejected run retained mail")
    run.call("write", input, apply: approval)
    check(count.call == 10 && db.query("SELECT DISTINCT subject FROM {prefix}privatemessages").rows == [["Conversation"]],
      "Missing native copies or subject fallback")
    ids = db.query("SELECT username,uid FROM {prefix}users").rows.to_h
    alice, bob, clare, dave, eve = PEOPLE.map { |name| ids.fetch(name) }
    deadlines = {}
    store = -> { BoardMove::NativeHistoryStore.new(db, engine, key) }
    db.snapshot do
      store.call.read do |row|
        next unless row["kind"] == "mail_deadline"
        deadlines[(row.dig("data", "cutoff") - stamp) / 3600] = row
      end
    end
    check(deadlines.keys.sort == [1, 2, 3, 4], "Missing protected letter")
    copies = deadlines.transform_values { |row| BoardMove::NativeMailDeadline.binding!(row).fetch("ids") }
    read = lambda do |name, expected_files|
      before = seals.call
      output = make_dir.call(name)
      run.call("read", output)
      check(before == seals.call, "Read changed protected history")
      package = BoardMove::Package.new(output)
      letters, issues, files = [], [], []
      package.each do |row|
        case row["type"]
        when "mail_item", "message" then letters << row
        when "issue" then issues << row
        when "mail_file" then files << row
        end
      end
      check(letters.map { |letter| letter["id"] }.uniq.size == letters.size, "Duplicate synthetic letter identity")
      check(files.size == expected_files.size, "Wrong number of returned private files in #{name}")
      expected_files.each do |id|
        parent = letters.find { |letter| letter["subject"] == subject(id) }
        file = files.find { |entry| entry["name"] == "private-#{id}.bin" }
        check(parent && parent["type"] == "mail_item" && file && file["mail"] == parent["id"] &&
          file["released"] == false && package.bytes(file) == payload(id), "Protected file moved or published in #{name}")
      end
      [letters, issues]
    end

    letters, issues = read.call("initial", [1, 2])
    check(letters.size == 4 && issues.none? { |i| i["kind"] == "message_deadline" }, "Colliding sends omitted or merged")
    [clare, dave].each_with_index do |bcc, n|
      item = letters.find { |letter| letter["subject"] == subject(n + 1) }
      check(item["sent"] && item["sender"] == alice && item["imported_until"] == stamp + (n + 1) * 3600 &&
        item["recipients"].map { |c| c.values_at("member", "kept", "blind") } == [[bob, true, false], [bcc, true, true]],
        "Incorrect BCC audience or cutoff")
    end
    directs = letters.select { |letter| letter["type"] == "message" }
    check(directs.map { |row| row["imported_until"] }.sort == [stamp + 10800, stamp + 14400], "Identical directs collapsed")

    # An unbound native delivery has no right to an archived title, file
    # or deadline, even when it shares every native grouping field.
    db.query(<<~SQL)
      INSERT INTO {prefix}privatemessages (uid,toid,fromid,folder,subject,message,dateline,status,recipients,smilieoff,includesig,receipt)
      SELECT uid,toid,fromid,folder,subject,message,dateline,status,recipients,smilieoff,includesig,receipt
      FROM {prefix}privatemessages WHERE pmid=#{copies.fetch(3).last}
    SQL
    rows, = read.call("native-only", [1, 2])
    unbound = rows.reject { |row| row.key?("imported_until") }
    check(rows.size == 5 && unbound.one? && !unbound.first["sent"] && unbound.first["subject"] == "Conversation" &&
      unbound.first.fetch("recipients").map { |c| c["member"] } == [bob], "An unrelated copy inherited protected metadata")

    earlier = deadlines.fetch(3)
    db.snapshot(write: true, commit: true) do
      archive = store.call.read(writing: true)
      archive.append(earlier.merge("origin" => SecureRandom.hex(16), "data" => earlier["data"].merge("cutoff" => stamp + 1)))
      archive.finish
    end
    rows, = read.call("duplicate-deadline", [1, 2])
    check(rows.select { |r| r["type"] == "message" }.map { |r| r["imported_until"] }.sort == [stamp + 1, stamp + 14400],
      "Earlier elapsed cutoff renewed or applied to wrong letter")

    # Remove sender and BCC from one envelope. Keep only the public
    # delivery and update its read status. Neither other letter changes.
    sent, received, blind = copies.fetch(1)
    db.query("DELETE FROM {prefix}privatemessages WHERE pmid=#{sent}")
    db.update("privatemessages", "pmid", blind, folder: 4)
    db.update("privatemessages", "pmid", received, status: 1)
    rows, = read.call("narrow", [1, 2])
    item = rows.find { |row| row["subject"] == subject(1) }
    check(!item["sent"] && item["imported_until"] == stamp + 3600 &&
      item["recipients"].map { |c| c.values_at("member", "kept", "read") } == [[bob, true, true]], "A removed copy returned")
    check(rows.find { |r| r["subject"] == subject(2) }["recipients"].last["member"] == dave, "Other letter changed")

    db.update("privatemessages", "pmid", received, message: "Edited private copy")
    rows, issues = read.call("edited", [2])
    check(rows.size == 4 && rows.none? { |r| r["body"] == "Edited private copy" || r["subject"] == subject(1) } &&
      issues.any? { |i| i["kind"] == "message_deadline" }, "Altered copy obtained a new retention window")

    # A reassigned blind row must not inherit the file or old audience.
    require app.join("lib/board_move/mybb_mail").to_s
    last = copies.fetch(2).last
    db.update("privatemessages", "pmid", last, uid: eve, toid: eve, recipients: BoardMove::MybbMail::AddressList.dump([bob], [eve]))
    rows, = read.call("different-owner", [])
    check(rows.size == 3 && rows.none? { |r| r["subject"] == subject(2) }, "Reassigned reader obtained a protected letter")
    db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{copies.values.flatten.join(',')})")
    rows, = read.call("gone", [])
    check(rows.one? && !rows.first["sent"] && !rows.first.key?("imported_until"), "Archive resurrected deleted copies")
    # Native rows need not be adjacent. Two new pairs surround one another
    # in PM ID order and are authenticated in reverse sent order. Change just
    # one reader's read flag after binding, without affecting either cutoff.
    db.snapshot(write: true, commit: true) do
      history = BoardMove::NativeHistory.new(db, engine, Struct.new(:history_key).new(key))
      history.prepare
      insert = lambda do |sent_copy|
        db.insert("privatemessages", uid: sent_copy ? alice : bob, toid: bob, fromid: alice,
          recipients: BoardMove::MybbMail::AddressList.dump([bob], []), folder: sent_copy ? 2 : 1,
          dateline: stamp, message: "Same synthetic body", subject: "Conversation", status: sent_copy ? 1 : 0,
          smilieoff: 1, includesig: 0, receipt: 0)
      end
      outer, inner = insert.call(true), insert.call(true)
      inner_received, outer_received = insert.call(false), insert.call(false)
      { 6 => [inner, inner_received], 5 => [outer, outer_received] }.each do |id, pair|
        cutoff = stamp + id * 3600
        mail = { "type" => "mail_item", "id" => id, "sender" => alice, "time" => stamp, "subject" => subject(id),
          "body" => "Same synthetic body", "sent" => true, "imported_until" => cutoff,
          "recipients" => [{ "member" => bob, "read" => false, "blind" => false, "kept" => true }] }
        check(history.save_mail_deadline(mail, ids: pair, expires: cutoff), "Failed interleaved deadline capture")
        check(history.save_mail_subject(mail, ids: pair, expires: cutoff), "Failed interleaved subject capture")
      end
      history.finish
      db.update("privatemessages", "pmid", inner_received, status: 1)
    end
    rows, = read.call("interleaved", [])
    check(rows.size == 3 && rows.one? { |row| !row.key?("imported_until") }, "Interleaved copies omitted or merged")
    [5, 6].each do |id|
      item = rows.find { |row| row["subject"] == subject(id) }
      check(item && item.values_at("recipient", "read", "imported_until") == [bob, id == 6, stamp + id * 3600],
        "Interleaved copies assigned by physical order")
    end
    puts "MyBB CLI: rollback, identical directs, two colliding BCC letters, held files, native-only copy, earliest cutoff, narrowing, edits, reassignment, deletion and interleaved IDs passed"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
