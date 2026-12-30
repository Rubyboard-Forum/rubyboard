#!/usr/bin/env ruby
# Full CLI private-folder and delivery state rehearsal. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa420 ruby test/ops/native_mail_filings.rb
# APPDIR may point to a separate private copy of the proposed release.
require "json"
require "open3"
require "tmpdir"
require "pathname"
require "set"
require "securerandom"
require "trilogy"
app = Pathname.new(ENV.fetch("APPDIR", File.expand_path("../..", __dir__))).realpath
%w[board_transfer board_transfer/database board_move board_move/package board_move/native_history_store].each do |library|
  require app.join("lib", library).to_s
end
cli = app.join("bin", "forum-move").to_s
profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
abort "Choose supported profiles only" unless (ARGV - profiles.keys).empty?
profiles = profiles.slice(*ARGV) if ARGV.any?
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic profile schema templates" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
$stdout.sync = true

PEOPLE = %w[AliceFixture BobFixture ClareFixture DaveFixture EveFixture].freeze
LONG = "FilingSecret " + "é" * 25

def check(ok, error)
  raise error unless ok
end

def reject_delivery(record, entries)
  changed = record.merge("data" => record.fetch("data").merge("entries" => JSON.generate(entries)))
  BoardMove::HistoryRecord.validate!(changed)
  raise "Invalid protected recipient entry accepted"
rescue BoardMove::Invalid
  nil
end

def recipient(id, *labels, blind: false, read: false, inbox: true)
  row = { "member" => id, "blind" => blind, "kept" => true, "read" => read }
  row["labels"] = labels if labels.any?
  row["inbox"] = false unless inbox
  row
end

ACTIONS = { "replied" => true, "forwarded" => true, "forwarded_message" => true }.freeze

def package_fixture(path, stamp, phpbb)
  letters = {}
  add = lambda do |subject, recipients, sent: nil|
    id = letters.length + 1
    row = { "type" => "mail_item", "id" => id, "sender" => 1, "sent" => true, "time" => stamp + id,
      "subject" => subject, "body" => "Synthetic private text #{id}", "recipients" => recipients, "imported_until" => stamp + 3600 }
    row["sent_labels"] = sent if sent
    letters[subject] = BoardMove::MailItem.validate!(row)
  end
  add.call("Shared", [
    recipient(2, "FilingSecret Bob", LONG).merge(ACTIONS),
    recipient(3, "FilingSecret Blue", "FilingSecret Red", read: true, inbox: false).merge(ACTIONS),
    recipient(4, "FilingSecret Blind", LONG, blind: true, inbox: false).merge(ACTIONS.except("replied"))
  ], sent: ["FilingSecret Sent", "FilingSecret Drafted"])
  add.call("Native", [recipient(2, "Stock Folder", inbox: false, read: true).merge("replied" => true)])
  add.call("Move", [recipient(2, "FilingSecret Original", LONG, read: true).merge(ACTIONS)])
  add.call("Rename", [recipient(2)], sent: ["FilingSecret Pending", "FilingSecret Others"])
  add.call("Stale", [recipient(5, LONG).merge(ACTIONS)])
  add.call("Expired", [recipient(2)])
  # With no surviving native action marker this would be a direct message.
  # Recovering the historical marker must restore its mail_item shape first.
  lost = phpbb ? "forwarded" : "forwarded_message"
  add.call("Actions only", [recipient(2).merge(lost => true)])
  add.call("Self", [recipient(1, "FilingSecret Own", LONG).merge(ACTIONS)], sent: ["FilingSecret Out", LONG])
  BoardMove::Package.new(path).write("rubyboard") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      writer = BoardTransfer::Writer.new(file, "rubyboard")
      writer.add("forum", id: 1, name: "Fixture board")
      writer.add("topic", id: 1, title: "Fixture topic", pinned: false, locked: false)
      writer.add("post", id: 1, author: 1, name: "AliceFixture", time: stamp, body: "Synthetic public text")
      writer.finish
    end
    out.add("section", id: 1, name: "Fixture group", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    PEOPLE.each_with_index do |member, index|
      out.add("member", id: index + 1, name: member, signature: "", status: "active", time: stamp - 1_000)
    end

    out.add("mail_folder", member: 1, name: "FilingSecret Pending")
    out.add("mail_folder", member: 2, name: "FilingSecret Bob")
    letters.each_value { |row| out.add("mail_item", **row.except("type")) }
  end
  letters
end

def recipients(row)
  row = BoardMove::MailItem.expand(row) unless row.key?("recipients")
  row.fetch("recipients").to_h { |copy| [copy.fetch("member"), copy] }
end

def same_letter(expected, actual, label)
  actual = BoardMove::MailItem.expand(actual)
  columns = %w[sender sent sent_labels time subject body imported_until]
  check(actual.values_at(*columns) == expected.values_at(*columns), "#{label} sent filing, content or cutoff changed")
  check(recipients(actual) == recipients(expected), "#{label} independent delivery or label changed")
end

# Only schema definitions and a few stock configuration catalog tables
# from the previous isolated synthetic fixtures are reused. New users,
# forums and every test letter are created by the CLI itself.
def clone_fixture(db, conn, template, prefix, engine)
  rows = conn.query("SELECT table_name FROM information_schema.tables WHERE table_schema='#{template}' AND table_type='BASE TABLE'").rows.flatten
  names = rows.filter_map { |name| name.delete_prefix(prefix) if name.start_with?(prefix) }.reject { |name| name.start_with?("rubyboard_") }
  names.each do |table|
    check(/\A[a-zA-Z0-9_]+\z/.match?(table), "Unexpected schema table name")
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{prefix}#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  catalogs = if engine.start_with?("phpbb")
    { "groups" => "WHERE group_name IN ('GUESTS','REGISTERED','REGISTERED_COPPA','GLOBAL_MODERATORS','ADMINISTRATORS','BOTS','NEWLY_REGISTERED')", "acl_options" => "", "config" => "" }
  elsif engine.start_with?("smf")
    { "membergroups" => "WHERE id_group<=7", "settings" => "" }
  else
    { "usergroups" => "WHERE gid<=7", "settings" => "" }
  end
  catalogs.each do |table, filter|
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{prefix}#{table} #{filter}")
  end
  if engine.start_with?("phpbb")
    db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
    db.query("UPDATE {prefix}config SET config_value='photos' WHERE config_name='upload_path'")
    db.query("UPDATE {prefix}config SET config_value='faces' WHERE config_name='avatar_path'")
  elsif engine.start_with?("smf")
    db.query("UPDATE {prefix}settings SET value='photos' WHERE variable='attachmentUploadDir'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE variable IN ('custom_avatar_dir','avatar_directory')")
    db.query("UPDATE {prefix}settings SET value='0' WHERE variable IN ('recycle_board','recycle_enable')")
  else
    db.query("UPDATE {prefix}settings SET value='./photos' WHERE name='uploadspath'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE name='avatardir'")
  end
end

schema = "rb_mail_filing_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles.each_with_index do |(engine, suffix), index|
    puts "#{engine}: starting"
    prefix = "mf#{index}_"
    db = BoardTransfer::Database.new(connection, prefix)
    clone_fixture(db, connection, template, "#{base}#{suffix}_", engine)
    db = BoardTransfer::Database.new(connection, prefix)
    phpbb, smf = engine.start_with?("phpbb"), engine.start_with?("smf")
    messages, person, person_pk, person_name = if phpbb
      %w[privmsgs users user_id username]
    elsif smf
      %w[personal_messages members id_member member_name]
    else
      %w[privatemessages users uid username]
    end
    Dir.mktmpdir("filings-cli-") do |dir|
      root = Pathname.new(dir).realpath
      make_dir = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
      media, input = make_dir.call("media"), make_dir.call("input")
      %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
      key_file = root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      cipher = BoardMove::HistoryCipher.load!(key_file.to_s)
      stamp = Time.now.to_i - 120
      fixture = package_fixture(input, stamp, phpbb)
      run = lambda do |action, path, apply: nil, reject: nil|
        env = { "DB_NAME" => schema, "OFFLINE_COPY" => "yes", "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s, "HISTORY_KEY_FILE" => key_file.to_s,
          "APPLY" => apply, "PRESERVE_DRAFTS" => "no", "PRESERVE_MAIL_FILES" => "no", "PRESERVE_GROUP_MAIL" => "no" }
        output, error, status = Open3.capture3(env, cli, action, engine, path.to_s)
        check(!(output + error).match?(/Synthetic private text|FilingSecret/), "Review leaked private text")
        if reject
          check(!status.success? && reject.match?(error), "Expected #{reject.inspect}; got #{error}")
        else
          check(status.success?, "Native CLI #{engine} #{action} failed: #{error}")
        end
        output
      end
      read = lambda do |name|
        output = make_dir.call(name)
        run.call("read", output)
        rows = []
        issues = []
        BoardMove::Package.new(output).each do |row|
          rows << row if %w[message mail_item].include?(row["type"])
          issues << row if row["type"] == "issue"
        end
        check(rows.map { |r| r["subject"] }.uniq.size == rows.length, "Duplicate mailbox records")
        check(!issues.to_json.match?(/Synthetic private text|FilingSecret/), "Private data in issue log")
        [rows.to_h { |row| [row["subject"], row] }, issues]
      end
      seals = -> { db.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows }
      count = -> { db.query("SELECT COUNT(*) FROM {prefix}#{messages}").rows.first.first }
      run.call("prepare-history", key_file)
      db = BoardTransfer::Database.new(connection, prefix)
      initial = seals.call
      trial = run.call("write", input)
      approval = trial[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing trial approval")
      check(count.call.zero? && seals.call == initial, "Trial retained native or protected mail")
      run.call("write", input, apply: "0" * 64, reject: /changed/i)
      check(count.call.zero? && seals.call == initial, "Rejected approval retained mail")
      run.call("write", input, apply: approval)
      # A native read must never update a mailbox. Check actual columns,
      # independently of the protected data recovered into the new package.
      statuses = if phpbb
        "SELECT msg_id,user_id,folder_id,pm_unread,pm_replied,pm_forwarded FROM {prefix}privmsgs_to ORDER BY msg_id,user_id,folder_id"
      elsif smf
        "SELECT id_pm,id_member,deleted,is_read FROM {prefix}pm_recipients ORDER BY id_pm,id_member"
      else
        "SELECT pmid,uid,folder,status FROM {prefix}privatemessages ORDER BY pmid"
      end
      before = db.query(statuses).rows
      rows, issues = read.call("returned")
      check(db.query(statuses).rows == before, "Read changed native copy state")
      people = db.query("SELECT #{person_name},#{person_pk} FROM {prefix}#{person}").rows.to_h
      mapping = PEOPLE.each_with_index.to_h { |name, i| [i + 1, people.fetch(name)] }
      alice, bob, clare, dave, eve = mapping.values
      wanted = fixture.transform_values { |letter| BoardMove::MailItem.remap(letter) { |id| mapping.fetch(id) } }
      check(rows.keys.sort == wanted.keys.sort, "Missing or unexpected letters")
      wanted.each { |name, item| same_letter(item, rows.fetch(name), name) }
      check(rows.fetch("Rename")["type"] == "mail_item", "Recovered sent folder lost on a direct message")
      check(rows.fetch("Actions only")["type"] == "mail_item", "Recovered status discarded on direct message")
      check(issues.none? { |r| %w[mail_filing mail_delivery].include?(r["kind"]) }, "Unverified filing or status after fresh write")
      store = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
      records = []
      db.snapshot { store.call.read { |r| records << r } }
      names = wanted.to_h { |name, item| [item.fetch("time"), name] }
      ids = records.select { |r| r["kind"] == "mail_deadline" }.to_h do |r|
        [names.fetch(r.fetch("time")), BoardMove::NativeMailDeadline.binding!(r)["ids"]]
      end
      check(ids.keys.sort == wanted.keys.sort, "Missing private deadline")
      delivery = records.select { |r| r["kind"] == "mail_delivery" }
      check(delivery.map { |r| names.fetch(r["time"]) }.sort == ["Actions only", "Move", "Self", "Shared", "Stale"],
        "Missing or redundant protected delivery")
      check(delivery.all? { |r| r["expires"] == stamp + 3600 && !r.to_json.match?(/Synthetic private text|FilingSecret/) },
        "Unsafe delivery or wrong deadline")
      single = delivery.find { |r| names.fetch(r["time"]) == "Actions only" }
      actions = JSON.parse(single.dig("data", "entries"))
      check(actions.one? && actions.first["member"] == bob, "Unexpected action owner")
      reject_delivery(single, [actions.first.merge("member" => eve)])
      reject_delivery(single, [actions.first.merge("member" => alice)])
      reject_delivery(single, [actions.first.merge("markers" => ["read"])])
      reject_delivery(single, [actions.first.merge("markers" => ["replied", "replied"])])
      reject_delivery(single, [actions.first.merge("role" => "sent")])
      reject_delivery(single, actions * 2)
      entries = {}
      records.select { |r| r["kind"] == "mail_filing" }.each do |r|
        check(r["table"] == "mail_filings" && r["expires"] == stamp + 3600 && !r.to_json.include?("Synthetic private text"), "Unsafe filing")
        binding, placements = BoardMove::NativeMailFiling.unpack(r)
        name = ids.key(binding["ids"]) || raise("Unknown message in protected placement")
        placements.each do |entry|
          key = [name, entry["role"], entry["member"]]
          check(!entries.key?(key), "Duplicate filing")
          entries[key] = entry
        end
      end
      check(entries.keys.none? { |name, _, _| %w[Native Expired].include?(name) }, "Redundant archive for native placement")
      check(entries.fetch(["Shared","sent",alice])["labels"] == wanted["Shared"]["sent_labels"], "Missing protected sent labels")
      check(entries.fetch(["Shared","received",bob])["inbox"], "Missing protected inbox-plus-label copy")
      check(entries.fetch(["Shared","received",dave])["inbox"] == false, "Missing protected BCC placement")
      check(entries.key?(["Self","sent",alice]) && entries.key?(["Self","received",alice]), "Self copies conflated")
      # Independent native assertions: a representable folder must be in
      # the real mailbox. Keep the SMF 2.1 multi-delivery count safeguard.
      native_id, shared_id, move_id = %w[Native Shared Move].map { |name| ids.fetch(name).first }
      if phpbb
        observed = db.query("SELECT user_id,pm_unread,pm_replied,pm_forwarded FROM {prefix}privmsgs_to WHERE msg_id=#{shared_id}").rows
        check(observed.include?([bob,1,1,1]) && observed.include?([clare,0,1,1]) && observed.include?([dave,1,0,1]), "Wrong phpBB action baseline")
        folder = db.query("SELECT folder_id FROM {prefix}privmsgs_folder WHERE user_id=#{bob} AND folder_name='Stock Folder'").rows.dig(0,0)
        check(folder&.positive? && db.query("SELECT folder_id FROM {prefix}privmsgs_to WHERE msg_id=#{native_id} AND user_id=#{bob}").rows == [[folder]], "Missing real phpBB folder")
        check(db.query("SELECT user_id FROM {prefix}privmsgs_to WHERE msg_id=#{shared_id} AND folder_id>0").rows.empty?, "Invented phpBB folder")
        db.query("UPDATE {prefix}privmsgs_to SET folder_id=#{folder} WHERE msg_id=#{move_id} AND user_id=#{bob}")
        db.query("UPDATE {prefix}privmsgs_to SET pm_unread=0 WHERE msg_id=#{shared_id} AND user_id=#{bob}")
        db.query("UPDATE {prefix}privmsgs_folder SET folder_name='Edited by member' WHERE user_id=#{alice} AND folder_name='FilingSecret Pending'")
      elsif smf
        native = db.query("SELECT id_member,is_read FROM {prefix}pm_recipients WHERE id_pm=#{shared_id}").rows.to_h
        check(native == {bob => 2, clare => 3, dave => 0}, "Wrong SMF action baseline")
        db.query("UPDATE {prefix}pm_recipients SET is_read=3 WHERE id_pm=#{shared_id} AND id_member=#{bob}")
        if engine == "smf20"
          labels = db.query("SELECT message_labels FROM {prefix}members WHERE id_member=#{bob}").rows.dig(0,0).split(",")
          folder = labels.index("Stock Folder")
          check(folder && db.query("SELECT labels FROM {prefix}pm_recipients WHERE id_pm=#{native_id} AND id_member=#{bob}").rows == [[folder.to_s]], "Missing real SMF 2.0 folder")
          check(!entries.key?(["Shared","received",clare]), "Redundant archive for representable SMF 2.0 pair")
          db.query("UPDATE {prefix}pm_recipients SET labels='#{folder}' WHERE id_pm=#{move_id} AND id_member=#{bob}")
          db.query("UPDATE {prefix}members SET message_labels=REPLACE(message_labels,'FilingSecret Pending','Edited by member') WHERE id_member=#{alice}")
        else
          check(db.query("SELECT id_label FROM {prefix}pm_labeled_messages WHERE id_pm=#{shared_id}").rows.empty?, "SMF 2.1 installed an unsafe multi-copy label")
          folder = db.query("SELECT id_label FROM {prefix}pm_labels WHERE id_member=#{bob} AND name='Stock Folder'").rows.dig(0,0)
          check(folder&.positive? && db.query("SELECT id_label FROM {prefix}pm_labeled_messages WHERE id_pm=#{native_id}").rows == [[folder]], "Missing real SMF 2.1 folder")
          db.query("DELETE FROM {prefix}pm_labeled_messages WHERE id_pm=#{move_id}")
          db.insert("pm_labeled_messages", id_pm: move_id, id_label: folder)
          db.query("UPDATE {prefix}pm_recipients SET in_inbox=0 WHERE id_pm=#{move_id} AND id_member=#{bob}")
          db.query("UPDATE {prefix}pm_labels SET name='Edited by member' WHERE id_member=#{alice} AND name='FilingSecret Pending'")
        end
      else
        native = db.query("SELECT uid,status FROM {prefix}privatemessages WHERE pmid IN (#{ids["Shared"].join(",")})").rows.to_h
        check(native.values_at(bob, clare, dave) == [0,1,0], "Wrong MyBB action baseline")
        folders = db.query("SELECT pmfolders FROM {prefix}users WHERE uid=#{bob}").rows.dig(0,0)
        folder = folders[/(\d+)\*\*Stock Folder/, 1]&.to_i
        check(folder && folder >= 5 && db.query("SELECT folder FROM {prefix}privatemessages WHERE pmid IN (#{ids["Native"].join(",")}) AND uid=#{bob}").rows == [[folder]], "Missing real MyBB folder")
        check(db.query("SELECT uid FROM {prefix}privatemessages WHERE pmid IN (#{ids["Shared"].join(",")}) AND folder>4").rows.empty?, "Invented MyBB folder")
        db.query("UPDATE {prefix}privatemessages SET folder=#{folder} WHERE pmid IN (#{ids["Move"].join(",")}) AND uid=#{bob}")
        db.query("UPDATE {prefix}privatemessages SET status=1 WHERE pmid IN (#{ids["Shared"].join(",")}) AND uid=#{bob}")
        db.query("UPDATE {prefix}users SET pmfolders=REPLACE(pmfolders,'FilingSecret Pending','Edited by member') WHERE uid=#{alice}")
      end

      # A reused numeric mailbox ID must not inherit a protected placement.
      registered = phpbb ? "user_regdate" : (smf ? "date_registered" : "regdate")
      db.query("UPDATE {prefix}#{person} SET #{registered}=42 WHERE #{person_pk}=#{eve}")

      # Add an authentic elapsed placement using the native writer against
      # an otherwise plain direct letter. The letter itself is still live.
      elapsed = wanted.fetch("Expired").merge("imported_until" => stamp + 45,
        "recipients" => [recipient(bob, LONG).merge("forwarded" => true, "forwarded_message" => true)])
      db.snapshot(write: true, commit: true) do
        archive = store.call.read(writing: true)
        decision = BoardMove::NativeMailFiling.new(db, engine).save(elapsed, ids: ids.fetch("Expired"),
          expires: stamp + 45, store: archive, issue: ->(*) {})
        check(decision.first&.first == "protected", "Elapsed placement fixture failed to bind")
        status = BoardMove::NativeMailDelivery.new(db, engine).save(elapsed, ids: ids.fetch("Expired"),
          expires: stamp + 45, store: archive, issue: ->(*) {})
        check(status.first&.first == "protected", "Elapsed action fixture failed to bind")
        archive.finish
      end
      before = db.query(statuses).rows
      rows, issues = read.call("edited")
      check(db.query(statuses).rows == before, "Read restored markers into native mailbox")
      modified = wanted.fetch("Shared").merge("recipients" => wanted.fetch("Shared").fetch("recipients").map do |r|
        r["member"] == bob ? r.merge("read" => true) : r
      end)
      same_letter(modified, rows.fetch("Shared"), "Read-only change")
      moved = recipient(bob, "Stock Folder", inbox: false, read: true).merge(ACTIONS)
      same_letter(wanted.fetch("Move").merge("recipients" => [moved]), rows.fetch("Move"), "Folder change")
      same_letter(wanted.fetch("Rename").except("sent_labels"), rows.fetch("Rename"), "Renamed definition")
      same_letter(wanted.fetch("Expired"), rows.fetch("Expired"), "Expired placement")
      check(!rows.key?("Stale"), "Stale account received a previous owner's letter")
      check(issues.any? { |r| r["kind"] == "mail_filing" && r["reason"].include?("changed") }, "Native placement change not reported")

      # Change just Clare's action in the live clone. A change to this
      # copy wins over all lost flags on this side, never over the filing
      # or another person's protected action history.
      native_flags = if phpbb
        db.query("UPDATE {prefix}privmsgs_to SET pm_replied=0 WHERE msg_id=#{shared_id} AND user_id=#{clare}")
        { "forwarded_message" => true }
      elsif smf
        db.query("UPDATE {prefix}pm_recipients SET is_read=1 WHERE id_pm=#{shared_id} AND id_member=#{clare}")
        {}
      else
        db.query("UPDATE {prefix}privatemessages SET status=3 WHERE pmid IN (#{ids["Shared"].join(",")}) AND uid=#{clare}")
        { "replied" => true }
      end
      modified.fetch("recipients").map! do |r|
        r["member"] == clare ? r.except(*ACTIONS.keys).merge(native_flags) : r
      end
      before = db.query(statuses).rows
      rows, issues = read.call("changed-status")
      check(db.query(statuses).rows == before, "Read overwrote newer native action")
      same_letter(modified, rows.fetch("Shared"), "Changed native status")
      check(issues.any? { |r| r["kind"] == "mail_delivery" }, "Changed status not reported")

      # A removed blind copy must not come back, even through the sender's
      # intact address header. The sent half of self-mail is independent too.
      self_id = ids.fetch("Self").first
      if phpbb
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{shared_id} AND user_id=#{dave}")
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{self_id} AND user_id=#{alice} AND folder_id=-1")
      elsif smf
        db.query("UPDATE {prefix}pm_recipients SET deleted=1 WHERE id_pm=#{shared_id} AND id_member=#{dave}")
        db.query("UPDATE {prefix}personal_messages SET deleted_by_sender=1 WHERE id_pm=#{self_id}")
      else
        db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{ids["Shared"].join(",")}) AND uid=#{dave}")
        db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{ids["Self"].join(",")}) AND uid=#{alice} AND folder=2")
      end
      initial = seals.call
      review = run.call("prune-history", key_file)
      prune = review[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing prune review")
      check(JSON.parse(review.lines.first) == { "expired" => 2 } && initial == seals.call, "Incorrect expiry or pruning rehearsal")
      run.call("prune-history", key_file, apply: prune)
      rows, = read.call("after-prune")
      survivors = modified.fetch("recipients").map do |r|
        r["member"] == dave ? recipient(dave, blind: true).merge("kept" => false) : r
      end
      same_letter(modified.merge("recipients" => survivors), rows.fetch("Shared"), "Deleted blind copy")
      same_letter(wanted.fetch("Self").except("sent_labels").merge("sent" => false), rows.fetch("Self"), "Deleted self sent copy")
      same_letter(wanted.fetch("Expired"), rows.fetch("Expired"), "Pruned placement")
      same_letter(wanted.fetch("Native"), rows.fetch("Native"), "Unrelated delivery")
      # Competing authenticated histories are not a basis for inventing
      # a delivery action. The letter still has a live ordinary read flag.
      db.snapshot(write: true, commit: true) do
        archive = store.call.read(writing: true)
        archive.append(single.merge("origin" => SecureRandom.hex(16)))
        archive.finish
      end
      rows, issues = read.call("ambiguous")
      simple = wanted.fetch("Actions only").merge("recipients" => [recipient(bob)])
      same_letter(simple, rows.fetch("Actions only"), "Competing historical flags")
      check(issues.any? { |r| r["kind"] == "mail_delivery" }, "Conflicting delivery markers not reported")
      puts "#{engine}: #{entries.size} protected filings and #{delivery.size} delivery records, folder move, rename, read/status edits, self/BCC deletion, expiry, stale owner and rollback passed"
    end
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
