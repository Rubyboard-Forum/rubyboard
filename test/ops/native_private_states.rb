#!/usr/bin/env ruby
# Per-owner importance and action rehearsal on freshly populated private databases. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa484 ruby test/ops/native_private_states.rb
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

def check(ok, error)
  raise error unless ok
end

def invalid!(reason)
  yield
  raise reason
rescue BoardMove::Invalid
  nil
end

def recipient(member, read: true, blind: false, at: nil)
  { "member" => member, "read" => read, "blind" => blind, "kept" => true, "read_at" => at }.compact
end

def package_fixture(path, stamp)
  common = { "sender" => 1, "imported_until" => stamp + 3600 }
  rows = {}
  add = lambda do |id, subject, fields|
    item = common.merge("id" => id, "subject" => subject, "body" => "Synthetic private text #{subject}",
      "time" => stamp + rows.size + 1).merge(fields)
    BoardMove::MailItem.validate!(BoardMove::MailItem.expand(item))
    rows[subject] = item
  end

  envelope = { "type" => "mail_item", "sent" => true }
  mark = { "important" => true }
  sent = mark.merge("action" => "forwarded", "action_at" => stamp + 26)
  reply = { "action" => "replied", "action_at" => stamp + 27 }
  bob = recipient(2, at: stamp + 25).merge("replied" => true, "state" => reply.merge(mark))
  add.call(1, "Shared", envelope.merge("sent_state" => sent, "recipients" => [
    bob, recipient(3, read: false), recipient(4, blind: true).merge("forwarded" => true, "state" => sent),
    recipient(5).merge("replied" => true, "forwarded" => true, "state" => reply)
  ]))
  add.call(2, "Self", envelope.merge("sent_state" => mark, "recipients" => [
    recipient(1).merge("state" => reply, "replied" => true)
  ]))
  add.call(3, "Solo", envelope.merge("sent" => false, "recipients" => [bob]))
  add.call(4, "Sender", envelope.merge("sent_state" => { "action" => "replied" }, "recipients" => [
    recipient(3, read: false).merge("kept" => false)
  ]))
  add.call(5, "Expired", { "type" => "message", "recipient" => 2, "read" => true })
  add.call(6, "Marked", envelope.merge("recipients" => [recipient(2, read: false).merge("state" => mark)]))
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

    rows.each_value { |row| out.add(row.fetch("type"), **row.except("type")) }
  end
  rows
end

def recipients(row) = BoardMove::MailItem.expand(row).fetch("recipients").to_h { |copy| [copy.fetch("member"), copy] }

def same_letter(expected, actual, label)
  columns = %w[sender sent time subject body imported_until sent_state]
  converted = BoardMove::MailItem.expand(actual)
  check(converted.values_at(*columns) == expected.values_at(*columns), "#{label} address, content or cutoff changed")
  check(recipients(actual) == expected.fetch("recipients").to_h { |copy| [copy.fetch("member"), copy] },
    "#{label} read state, copy or timestamp changed")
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

schema = "rb_owner_states_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  cases = profiles.map { |engine, suffix| [engine, suffix, :stock] }
  if profiles.key?("mybb18")
    cases << ["mybb18", "mybb", :missing]
    cases << ["mybb18", "mybb", :signed]
  end
  cases << ["phpbb33", "phpbb", :unmarked] if profiles.key?("phpbb33")
  cases.each_with_index do |(engine, suffix, variant), index|
    puts "#{engine} #{variant}: starting"
    prefix = "ms#{index}_"
    db = BoardTransfer::Database.new(connection, prefix)
    clone_fixture(db, connection, template, "#{base}#{suffix}_", engine)
    db.query("ALTER TABLE {prefix}privatemessages DROP COLUMN statustime") if variant == :missing
    db.query("ALTER TABLE {prefix}privatemessages MODIFY COLUMN statustime INT NOT NULL DEFAULT 0") if variant == :signed
    db = BoardTransfer::Database.new(connection, prefix)
    db.query("ALTER TABLE {prefix}privmsgs_to DROP COLUMN pm_marked") if variant == :unmarked
    mybb = engine == "mybb18"
    native = mybb && variant == :stock
    phpbb, smf = engine.start_with?("phpbb"), engine.start_with?("smf")
    messages, person, person_pk, person_name = if phpbb
      %w[privmsgs users user_id username]
    elsif smf
      %w[personal_messages members id_member member_name]
    else
      %w[privatemessages users uid username]
    end
    Dir.mktmpdir("statustime-cli-") do |dir|
      root = Pathname.new(dir).realpath
      make_dir = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
      media, input = make_dir.call("media"), make_dir.call("input")
      %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
      key_file = root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      cipher = BoardMove::HistoryCipher.load!(key_file.to_s)
      stamp = Time.now.to_i - 120
      fixture = package_fixture(input, stamp)
      run = lambda do |action, path, apply: nil, reject: nil|
        env = { "DB_NAME" => schema, "OFFLINE_COPY" => "yes", "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s, "HISTORY_KEY_FILE" => key_file.to_s,
          "APPLY" => apply, "PRESERVE_DRAFTS" => "no", "PRESERVE_MAIL_FILES" => "no", "PRESERVE_GROUP_MAIL" => "no" }
        output, error, status = Open3.capture3(env, cli, action, engine, path.to_s)
        check(!(output + error).match?(/Synthetic private text|Private filing/), "Review leaked private text")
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
        check(!issues.to_json.match?(/Synthetic private text|Private filing/), "Private data in issue log")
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
      people = db.query("SELECT #{person_name},#{person_pk} FROM {prefix}#{person}").rows.to_h
      mapping = PEOPLE.each_with_index.to_h { |name, i| [i + 1, people.fetch(name)] }
      alice, bob, clare, dave, eve = mapping.values
      wanted = fixture.transform_values do |row|
        BoardMove::MailItem.remap(BoardMove::MailItem.expand(row)) { |id| mapping.fetch(id) }
      end
      store = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
      records = []
      db.snapshot { store.call.read { |r| records << r } }
      names = wanted.to_h { |name, item| [item.fetch("time"), name] }
      ids = records.select { |r| r["kind"] == "mail_deadline" }.to_h do |r|
        [names.fetch(r.fetch("time")), BoardMove::NativeMailDeadline.binding!(r)["ids"]]
      end
      check(ids.keys.sort == wanted.keys.sort, "Missing private deadline")
      evidence = records.select { |r| r["kind"] == "mail_delivery" }
      evidence.each do |record|
        name = names.fetch(record.fetch("time"))
        check(record["expires"] == stamp + 3600 && !record.to_json.match?(/Synthetic private text/), "Unsafe private status archive")
        binding, entries = BoardMove::NativeMailDelivery.unpack(record)
        check(binding.fetch("ids") == ids.fetch(name), "State bound to wrong letter")
        entries.each do |entry|
          original = wanted.fetch(name)
          source = entry["role"] == "sent" ? original["sent_state"] : recipients(original).fetch(entry.fetch("member"))["state"]
          check(entry.fetch("state", {}).all? { |key, value| source.fetch(key) == value }, "State crossed copy boundaries")
          invalid!("Rejected invalid owner role") do
            bad = [entry.merge("role" => "other")]
            BoardMove::HistoryRecord.validate!(record.merge("data" => record["data"].merge("entries" => bad.to_json)))
          end
          invalid!("Rejected invalid owner status") do
            bad = [entry.merge("state" => { "action" => "forwarded", "action_at" => record.fetch("expires") })]
            BoardMove::HistoryRecord.validate!(record.merge("data" => record["data"].merge("entries" => bad.to_json)))
          end
        end
      end
      shared, own = ids.fetch("Shared"), ids.fetch("Self")
      if phpbb && variant == :stock
        marked = db.query("SELECT user_id FROM {prefix}privmsgs_to WHERE msg_id=#{shared.first} AND pm_marked=1").rows.flatten.sort
        check(marked == [alice, bob, dave].sort, "Native important flags assigned to the wrong mailbox")
        sides = db.query("SELECT folder_id,pm_marked FROM {prefix}privmsgs_to WHERE msg_id=#{own.first}").rows.to_h
        check(sides == { -1 => 1, 0 => 0 }, "Sent and received self mail had the same mark")
      elsif mybb
        time_column = variant == :missing ? "0" : "statustime"
        flags = db.query("SELECT uid,status,#{time_column},receipt FROM {prefix}privatemessages WHERE pmid IN (#{shared.join(',')})").rows
        check(flags.sort == [[alice,4,native ? stamp + 26 : 0,0],[bob,3,native ? stamp + 27 : 0,0],
          [clare,0,0,0],[dave,4,native ? stamp + 26 : 0,0],[eve,3,native ? stamp + 27 : 0,0]].sort, "Wrong native action, timestamp or receipt")
      end
      rows, issues = read.call("returned")
      check(rows.keys.sort == wanted.keys.sort, "Missing or unexpected letters")
      wanted.each do |name, item|
        check(rows.fetch(name)["type"] == fixture.fetch(name)["type"], "Unexpected letter shape for #{name}")
        same_letter(item, rows.fetch(name), name)
      end
      check(issues.none? { |r| r["kind"] == "mail_delivery" }, "Unverified original mail state")

      # A still-readable direct letter with deliberately expired metadata.
      elapsed = wanted.fetch("Expired").merge("sent_state" => { "important" => true, "action" => "forwarded", "action_at" => stamp + 65 })
      db.snapshot(write: true, commit: true) do
        archive = store.call.read(writing: true)
        result = BoardMove::NativeMailDelivery.new(db, engine).save(elapsed, ids: ids.fetch("Expired"),
          expires: stamp + 75, store: archive, issue: ->(*) {})
        check(result.first.first == "protected", "Expired status fixture failed to bind")
        archive.finish
      end
      if phpbb
        if variant == :unmarked
          db.query("ALTER TABLE {prefix}privmsgs_to ADD COLUMN pm_marked TINYINT NOT NULL DEFAULT 0")
        end
        db.query("UPDATE {prefix}privmsgs_to SET pm_marked=0 WHERE msg_id=#{shared.first} AND user_id=#{bob}")
        db.query("UPDATE {prefix}privmsgs_to SET pm_marked=1 WHERE msg_id=#{shared.first} AND user_id=#{clare}")
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{shared.first} AND user_id=#{dave}")
        db.query("UPDATE {prefix}privmsgs_to SET pm_marked=2 WHERE msg_id=#{ids.fetch('Solo').first}")
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{own.first} AND folder_id=0")
      elsif smf
        db.query("UPDATE {prefix}pm_recipients SET is_read=1 WHERE id_pm=#{shared.first} AND id_member=#{bob}")
        db.query("UPDATE {prefix}pm_recipients SET deleted=1 WHERE id_pm=#{shared.first} AND id_member=#{dave}")
        db.query("UPDATE {prefix}pm_recipients SET deleted=1 WHERE id_pm=#{own.first}")
      else
        if variant == :missing
          db.query("ALTER TABLE {prefix}privatemessages ADD COLUMN statustime INT UNSIGNED NOT NULL DEFAULT 0")
        elsif variant == :signed
          db.query("ALTER TABLE {prefix}privatemessages MODIFY COLUMN statustime INT UNSIGNED NOT NULL DEFAULT 0")
        end
        db.query("UPDATE {prefix}privatemessages SET statustime=#{stamp + 63} WHERE pmid IN (#{shared.join(',')}) AND uid=#{bob}")
        db.query("UPDATE {prefix}privatemessages SET status=3,statustime=#{stamp + 64} WHERE pmid IN (#{shared.join(',')}) AND uid=#{alice}")
        db.query("UPDATE {prefix}privatemessages SET folder=4 WHERE pmid IN (#{shared.join(',')}) AND uid=#{dave}")
        db.query("UPDATE {prefix}privatemessages SET folder=4 WHERE pmid IN (#{own.join(',')}) AND folder=1")
        db.query("UPDATE {prefix}privatemessages SET statustime=#{stamp - 1} WHERE pmid IN (#{ids.fetch('Solo').join(',')})")
      end
      before = seals.call
      rows, issues = read.call("changed")
      check(before == seals.call && rows.fetch("Expired")["type"] == "message", "Recovery rewrote history or restored expired status")
      shared_now = rows.fetch("Shared")
      people_now = recipients(shared_now)
      check(!people_now.fetch(dave)["kept"] && !people_now.fetch(dave).key?("state"), "Deleted blind copy regained earlier status")
      check(!recipients(rows.fetch("Self")).fetch(alice)["kept"], "Deleted received self copy reappeared")
      if phpbb
        check(!people_now.fetch(bob)["state"].key?("important") && people_now.fetch(bob)["state"]["action_at"] == stamp + 27,
          "Unmarking restored importance or discarded an independent action")
        check(people_now.fetch(clare)["state"] == { "important" => true }, "New native important flag lost")
        check(!recipients(rows.fetch("Solo")).fetch(bob)["state"]["important"], "Malformed native important flag treated as true")
      elsif smf
        check(people_now.fetch(bob)["state"] == { "important" => true }, "Action edit lost independent important mark or restored old time")
      else
        check(people_now.fetch(bob)["state"] == { "important" => true, "action" => "replied", "action_at" => stamp + 63 }, "New action time lost")
        check(recipients(rows.fetch("Solo")).fetch(bob)["state"] == { "important" => true }, "Replaced invalid timestamp restored old action date")
        check(shared_now["sent_state"] == { "important" => true, "action" => "replied", "action_at" => stamp + 64 }, "New sender action lost")
      end
      registered = phpbb ? "user_regdate" : (smf ? "date_registered" : "regdate")
      db.query("UPDATE {prefix}#{person} SET #{registered}=42 WHERE #{person_pk}=#{clare}")
      rows, = read.call("stale")
      check(!rows.key?("Shared"), "Reassigned account inherited old correspondence")
      puts "#{engine} #{variant}: six owner-state letters, independent self/BCC copies, changed marks/actions, deletion, stale identity, expiry and rollback passed"
    end
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
