#!/usr/bin/env ruby
# Read-time rehearsal on freshly populated private databases. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa420 ruby test/ops/native_mail_read_times.rb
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
  # The direct and multi-address namespaces deliberately reuse IDs.
  simple = { "type" => "message", "recipient" => 2, "read" => true }
  add.call(1, "Recorded", simple.merge("read_at" => stamp + 23))
  add.call(2, "Unknown", simple)
  add.call(3, "Expired", simple)
  add.call(4, "Unopened", simple.merge("read" => false))
  add.call(5, "Border", simple.merge("read_at" => stamp + 5))
  envelope = { "type" => "mail_item", "sent" => true }
  add.call(1, "Shared", envelope.merge("recipients" => [
    recipient(2, at: stamp + 31), recipient(3, at: stamp + 32),
    recipient(4, at: stamp + 33, blind: true), recipient(5, read: false)
  ]))
  add.call(2, "Self", envelope.merge("recipients" => [recipient(1, at: stamp + 42)]))
  add.call(3, "One side", envelope.merge("sent" => false, "recipients" => [recipient(3, at: stamp + 43)]))
  add.call(4, "Actions", envelope.merge("recipients" => [
    recipient(2, at: stamp + 44).merge("replied" => true, "forwarded" => true, "labels" => ["Private filing"])
  ]))
  add.call(5, "Deleted", envelope.merge("recipients" => [recipient(3, read: false).merge("kept" => false)]))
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

def validate_times!(sample)
  invalid!("Read timestamp with no read flag accepted") do
    BoardMove::MailItem.validate!(BoardMove::MailItem.expand(sample.merge("read" => false)))
  end
  [sample["time"] - 1, Time.now.to_i + 600, "1234", false].each do |time|
    invalid!("Invalid read timestamp accepted") do
      BoardMove::MailItem.validate!(BoardMove::MailItem.expand(sample.merge("read_at" => time)))
    end
  end
  invalid!("Timestamp at cutoff accepted") do
    BoardMove::MailItem.validate!(BoardMove::MailItem.expand(sample.merge("imported_until" => sample["read_at"])))
  end
  invalid!("Deleted copy accepted a read time") do
    BoardMove::MailItem.validate!(BoardMove::MailItem.expand(sample).merge("recipients" => [
      recipient(2, at: sample["read_at"]).merge("kept" => false)
    ]))
  end
end

def recipients(row) = BoardMove::MailItem.expand(row).fetch("recipients").to_h { |copy| [copy.fetch("member"), copy] }

def same_letter(expected, actual, label)
  columns = %w[sender sent time subject body imported_until]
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

schema = "rb_read_times_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  cases = profiles.map { |engine, suffix| [engine, suffix, :stock] }
  if profiles.key?("mybb18")
    cases << ["mybb18", "mybb", :missing]
    cases << ["mybb18", "mybb", :signed]
  end
  cases.each_with_index do |(engine, suffix, variant), index|
    puts "#{engine} #{variant}: starting"
    prefix = "rt#{index}_"
    db = BoardTransfer::Database.new(connection, prefix)
    clone_fixture(db, connection, template, "#{base}#{suffix}_", engine)
    db.query("ALTER TABLE {prefix}privatemessages DROP COLUMN readtime") if variant == :missing
    db.query("ALTER TABLE {prefix}privatemessages MODIFY COLUMN readtime INT NOT NULL DEFAULT 0") if variant == :signed
    db = BoardTransfer::Database.new(connection, prefix)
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
    Dir.mktmpdir("readtime-cli-") do |dir|
      root = Pathname.new(dir).realpath
      make_dir = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
      media, input = make_dir.call("media"), make_dir.call("input")
      %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
      key_file = root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      cipher = BoardMove::HistoryCipher.load!(key_file.to_s)
      stamp = Time.now.to_i - 120
      fixture = package_fixture(input, stamp)
      validate_times!(fixture.fetch("Recorded"))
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
      evidence = records.select { |r| r["kind"] == "mail_read_time" }
      expected = ["Actions", "Border", "One side", "Recorded", "Self", "Shared"]
      check(evidence.map { |r| names.fetch(r["time"]) }.sort == (native ? [] : expected),
        "Missing or redundant read-time archive")
      evidence.each do |record|
        name = names.fetch(record.fetch("time"))
        check(record["table"] == "mail_read_times" && record["expires"] == stamp + 3600 &&
          !record.to_json.match?(/Synthetic private text|Private filing/), "Unsafe private time archive")
        binding, entries = BoardMove::NativeMailReadTime.unpack(record)
        check(binding.fetch("ids") == ids.fetch(name), "Read time bound to wrong native copies")
        times = wanted.fetch(name).fetch("recipients").select { |copy| copy["read_at"] }
        exact = times.map { |copy| copy.slice("member", "read_at").merge("role" => "received") }
        check(entries == exact, "Different or inferred protected times")
        reject = [[entries.first.merge("read_at" => record["expires"])], entries * 2,
          [entries.first.merge("role" => "sent")]]
        reject << [entries.first.merge("member" => alice)] unless name == "Self"
        reject.each do |bad|
          invalid!("Invalid date, recipient or duplicate in protected read history") do
            BoardMove::HistoryRecord.validate!(record.merge("data" => record["data"].merge("entries" => JSON.generate(bad))))
          end
        end
      end
      if mybb
        timestamp = variant == :missing ? "0" : "readtime"
        db.query("SELECT subject,uid,folder,receipt,#{timestamp} FROM {prefix}privatemessages").rows.each do |subject, uid, folder, receipt, readtime|
          copy = wanted.fetch(subject).fetch("recipients").find { |c| c["member"] == uid }
          date = native && folder == 1 ? copy&.fetch("read_at", nil) : nil
          check(receipt == 0 && readtime == (date || 0), "Receipt enabled, inferred time, sender disclosure or wrong native date")
        end
      end
      rows, issues = read.call("returned")
      check(rows.keys.sort == wanted.keys.sort, "Missing or unexpected letters")
      wanted.each do |name, item|
        check(rows.fetch(name)["type"] == fixture.fetch(name)["type"], "Unexpected letter shape for #{name}")
        same_letter(item, rows.fetch(name), name)
      end
      check(issues.none? { |r| r["kind"] == "mail_read_time" }, "Unverified original read time")

      # The ordinary letter is still live but its former read time has
      # expired. This row must be ignored even before the operator prunes it.
      elapsed = wanted.fetch("Expired").merge("imported_until" => stamp + 75,
        "recipients" => [recipient(bob, at: stamp + 70)])
      db.snapshot(write: true, commit: true) do
        archive = store.call.read(writing: true)
        result = BoardMove::NativeMailReadTime.new(db, engine).save(elapsed, ids: ids.fetch("Expired"),
          expires: stamp + 75, store: archive, issue: ->(*) {})
        check(result == ["protected"], "Expired fixture failed to bind")
        archive.finish
      end
      shared = ids.fetch("Shared")
      recorded = ids.fetch("Recorded")
      unopened = ids.fetch("Unopened")
      if phpbb
        db.query("UPDATE {prefix}privmsgs_to SET pm_unread=1 WHERE msg_id IN (#{shared.first},#{recorded.first}) AND user_id=#{bob}")
        db.query("UPDATE {prefix}privmsgs_to SET pm_unread=0 WHERE msg_id=#{shared.first} AND user_id=#{eve}")
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{shared.first} AND user_id=#{dave}")
        db.query("UPDATE {prefix}privmsgs_to SET pm_unread=0 WHERE msg_id=#{unopened.first} AND user_id=#{bob}")
      elsif smf
        db.query("UPDATE {prefix}pm_recipients SET is_read=0 WHERE id_pm IN (#{shared.first},#{recorded.first}) AND id_member=#{bob}")
        db.query("UPDATE {prefix}pm_recipients SET is_read=1 WHERE id_pm=#{shared.first} AND id_member=#{eve}")
        db.query("UPDATE {prefix}pm_recipients SET deleted=1 WHERE id_pm=#{shared.first} AND id_member=#{dave}")
        db.query("UPDATE {prefix}pm_recipients SET is_read=1 WHERE id_pm=#{unopened.first} AND id_member=#{bob}")
      else
        # A later installation can add/fix the stock column. The date on
        # that actual delivery must win over the encrypted return copy.
        if variant == :missing
          db.query("ALTER TABLE {prefix}privatemessages ADD COLUMN readtime INT UNSIGNED NOT NULL DEFAULT 0")
        elsif variant == :signed
          db.query("ALTER TABLE {prefix}privatemessages MODIFY COLUMN readtime INT UNSIGNED NOT NULL DEFAULT 0")
        end
        db.query("UPDATE {prefix}privatemessages SET status=0 WHERE pmid IN (#{(shared + recorded).join(",")}) AND uid=#{bob}")
        db.query("UPDATE {prefix}privatemessages SET status=1 WHERE pmid IN (#{shared.join(",")}) AND uid=#{eve}")
        db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{shared.join(",")}) AND uid=#{dave}")
        db.query("UPDATE {prefix}privatemessages SET status=1 WHERE pmid IN (#{unopened.join(",")}) AND uid=#{bob}")
        db.query("UPDATE {prefix}privatemessages SET readtime=#{stamp + 85} WHERE pmid IN (#{shared.join(",")}) AND uid=#{clare}")
        db.query("UPDATE {prefix}privatemessages SET readtime=#{stamp + 87} WHERE pmid IN (#{ids["Border"].join(",")}) AND uid=#{bob}")
        db.query("UPDATE {prefix}privatemessages SET readtime=#{stamp - 1} WHERE pmid IN (#{ids["Unknown"].join(",")}) AND uid=#{bob}")
      end

      changed = wanted.merge(
        "Recorded" => wanted.fetch("Recorded").merge("recipients" => [recipient(bob, read: false)]),
        "Unopened" => wanted.fetch("Unopened").merge("recipients" => [recipient(bob)]),
        "Shared" => wanted.fetch("Shared").merge("recipients" => [
          recipient(bob, read: false), recipient(clare, at: stamp + (mybb ? 85 : 32)),
          recipient(dave, blind: true, read: false).merge("kept" => false), recipient(eve)
        ])
      )
      if mybb
        changed["Border"] = wanted.fetch("Border").merge("recipients" => [recipient(bob, at: stamp + 87)])
      end
      rows, issues = read.call("changed")
      changed.each { |name, item| same_letter(item, rows.fetch(name), "Changed #{name}") }
      check(issues.any? { |r| r["kind"] == "mail_read_time" }, "Bad native timestamp not reported") if mybb

      before = seals.call
      review = run.call("prune-history", key_file)
      pruning = review[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing prune review")
      check(JSON.parse(review.lines.first) == { "expired" => 1 } && before == seals.call,
        "Wrong expiry scope or pruning trial")
      run.call("prune-history", key_file, apply: pruning)
      check(seals.call.size == before.size - 1, "Expired history remains")
      rows, = read.call("pruned")
      changed.each { |name, item| same_letter(item, rows.fetch(name), "After prune #{name}") }

      # No former account may inherit timestamps, even when reusing an ID.
      registered = phpbb ? "user_regdate" : (smf ? "date_registered" : "regdate")
      db.query("UPDATE {prefix}#{person} SET #{registered}=42 WHERE #{person_pk}=#{clare}")
      rows, = read.call("stale")
      check(!rows.key?("Shared") && !rows.key?("One side"), "Stale owner inherited another reader's correspondence")
      same_letter(changed.fetch("Self"), rows.fetch("Self"), "Unrelated surviving mail")
      puts "#{engine} #{variant}: 10 letters, #{evidence.size} protected read-time records, " \
        "read changes, deletion, stale identity, expiry and rollback passed"
    end
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
