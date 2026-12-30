#!/usr/bin/env ruby
# Full private CLI writes/reads against newly created synthetic schemas.
# TEMPLATE_DB/PREFIX point only to prior synthetic stock profile fixtures.
# No native accounts, private messages or protected records are copied.
require "json"
require "open3"
require "tmpdir"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history_store"

abort "Choose a fresh synthetic mail deadline database" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Arb_mail_deadline42_[a-z0-9_]{1,30}\z/.match?(ENV.fetch("DB_NAME")) && File.socket?(ENV.fetch("DB_SOCKET"))
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic profile schema templates" unless template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
abort "Expected a fresh database" unless connection.query("SHOW TABLES").rows.empty?
cli = File.expand_path("../../bin/forum-move", __dir__)


def check(value, error)
  raise error unless value
end

def recipient(id, blind: false, read: false) = { "member" => id, "blind" => blind, "kept" => true, "read" => read }

def package_fixture(path, stamp)
  cutoff = stamp + 3_600
  rows = [
    { "type" => "message", "id" => 1, "sender" => 1, "recipient" => 2, "read" => false, "time" => stamp,
      "subject" => "Direct shorter", "body" => "Synthetic private direct text", "imported_until" => cutoff },
    { "type" => "message", "id" => 2, "sender" => 1, "recipient" => 2, "read" => false, "time" => stamp + 1,
      "subject" => "Direct ordinary", "body" => "Synthetic ordinary direct text" },
    { "type" => "message", "id" => 3, "sender" => 2, "recipient" => 1, "read" => true, "time" => stamp - 190 * 86_400,
      "subject" => "Direct retained", "body" => "Synthetic retained direct text", "imported_until" => cutoff },
    { "type" => "mail_item", "id" => 1, "sender" => 1, "sent" => true, "recipients" => [recipient(2), recipient(3, read: true), recipient(4, blind: true)],
      "time" => stamp + 2, "subject" => "Envelope shorter", "body" => "Synthetic private envelope text", "imported_until" => cutoff },
    { "type" => "mail_item", "id" => 2, "sender" => 1, "sent" => false, "recipients" => [recipient(2)],
      "time" => stamp + 3, "subject" => "Envelope ordinary", "body" => "Synthetic ordinary envelope text" },
    { "type" => "message", "id" => 4, "sender" => 1, "recipient" => 2, "read" => false, "time" => stamp,
      "subject" => "Elapsed input", "body" => "Synthetic already expired", "imported_until" => stamp + 1 }
  ]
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
    %w[AliceFixture BobFixture ClareFixture DaveFixture].each_with_index do |member, index|
      out.add("member", id: index + 1, name: member, signature: "", status: "active", time: stamp - 1_000)
    end
    rows.each do |row|
      type = row.fetch("type")
      out.add(type, **row.except("type"))
    end
  end
  rows.reject { |row| row["subject"] == "Elapsed input" }.to_h do |row|
    [row["subject"], row.fetch("imported_until", row.fetch("time") + 180 * 86_400)]
  end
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

begin
  { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
    "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }.each_with_index do |(engine, suffix), index|
    prefix = "md#{index}_"
    db = BoardTransfer::Database.new(connection, prefix)
    clone_fixture(db, connection, template, "#{base}#{suffix}_", engine)
    db = BoardTransfer::Database.new(connection, prefix)
    phpbb, smf = engine.start_with?("phpbb"), engine.start_with?("smf")
    messages, pk, subject, body, sender, sent_time, person, person_pk, person_name = if phpbb
      %w[privmsgs msg_id message_subject message_text author_id message_time users user_id username]
    elsif smf
      %w[personal_messages id_pm subject body id_member_from msgtime members id_member member_name]
    else
      %w[privatemessages pmid subject message fromid dateline users uid username]
    end
    Dir.mktmpdir("deadline-cli-") do |dir|
      root = Pathname.new(dir).realpath
      make_dir = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
      media, input = make_dir.call("media"), make_dir.call("input")
      %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
      key_file = root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      key = BoardMove::HistoryCipher.load!(key_file.to_s)
      stamp = Time.now.to_i - 120
      wanted = package_fixture(input, stamp)
      run = lambda do |action, path, apply: nil, protected: true, reject: nil|
        env = { "OFFLINE_COPY" => "yes", "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s, "HISTORY_KEY_FILE" => protected ? key_file.to_s : nil,
          "APPLY" => apply, "PRESERVE_DRAFTS" => "no", "PRESERVE_MAIL_FILES" => "no", "PRESERVE_GROUP_MAIL" => "no" }
        output, error, status = Open3.capture3(env, cli, action, engine, path.to_s)
        check(!(output + error).include?("Synthetic private direct text") && !(output + error).include?("Synthetic private envelope text"), "Review leaked private text")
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
        [rows.to_h { |row| [row["subject"], row] }, issues]
      end
      seals = -> { db.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows }
      count = -> { db.query("SELECT COUNT(*) FROM {prefix}#{messages}").rows.first.first }
      first_trial = run.call("write", input, protected: false)
      check(first_trial.include?("Earlier source mail deadline requires prepared protected history") && first_trial.include?("no verified protected return deadline"), "Unprepared cutoff decisions missing")
      check(count.call.zero?, "Unprepared trial retained native letters")
      run.call("prepare-history", key_file)
      db = BoardTransfer::Database.new(connection, prefix)
      initial = seals.call
      trial = run.call("write", input)
      approval = trial[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing trial approval")
      check(count.call.zero? && seals.call == initial, "Trial retained native or encrypted mail")
      run.call("write", input, apply: "0" * 64, reject: /changed/i)
      check(count.call.zero? && seals.call == initial, "Wrong review retained mail")
      run.call("write", input, apply: approval)
      run.call("write", input, apply: approval, reject: /already moved/i)
      rows, = read.call("returned")
      check(rows.transform_values { |row| row.fetch("imported_until") } == wanted, "Native deadlines changed")
      check(rows.fetch("Direct shorter")["type"] == "message" && rows.fetch("Direct ordinary")["type"] == "message" && rows.fetch("Envelope shorter")["type"] == "mail_item", "Deadline changed mail envelope classification")
      native_ids = db.query("SELECT #{person_name},#{person_pk} FROM {prefix}#{person}").rows.to_h
      alice, bob, clare, dave = %w[AliceFixture BobFixture ClareFixture DaveFixture].map { |name| native_ids.fetch(name) }
      stored = []
      store = -> { BoardMove::NativeHistoryStore.new(db, engine, key) }
      db.snapshot { store.call.read { |row| stored << row } }
      durable = stored.select { |row| row["kind"] == "mail_deadline" }
      check(durable.size == wanted.size && durable.all? { |row| !row.key?("expires") && row["data"].keys.sort == %w[binding cutoff] }, "Wrong durable protected deadline shape or count")
      check(durable.none? { |row| row.to_json.include?("Synthetic private") || row.to_json.include?("Direct shorter") }, "Deadline archive contains plaintext")
      first = durable.find { |row| row["member"] == alice && row["time"] == stamp }
      envelope = durable.find { |row| row["member"] == alice && row["time"] == stamp + 2 }
      check(first && envelope, "Missing native mail identity anchors")
      binding = BoardMove::NativeMailDeadline.binding!(envelope)
      # Read status/folder changes and retained audience shrink are native
      # actions, not a reason to restart a private history retention clock.
      if phpbb
        id = binding["ids"].first
        folder = db.insert("privmsgs_folder", user_id: bob, folder_name: "Private fixture folder", pm_count: 1)
        db.query("UPDATE {prefix}privmsgs_to SET pm_unread=0,folder_id=#{folder} WHERE msg_id=#{id} AND user_id=#{bob}")
      elsif smf
        id = binding["ids"].first
        if engine == "smf20"
          db.update("members", "id_member", bob, message_labels: "Private fixture folder")
          db.query("UPDATE {prefix}pm_recipients SET is_read=1,labels='0' WHERE id_pm=#{id} AND id_member=#{bob}")
        else
          label = db.insert("pm_labels", id_member: bob, name: "Private fixture folder")
          db.insert("pm_labeled_messages", id_pm: id, id_label: label)
          db.query("UPDATE {prefix}pm_recipients SET is_read=1,in_inbox=0 WHERE id_pm=#{id} AND id_member=#{bob}")
        end
      else
        ids = binding["ids"].join(",")
        db.update("users", "uid", bob, pmfolders: '0**$%%$1**$%%$2**$%%$3**$%%$4**$%%$5**Private fixture folder')
        db.query("UPDATE {prefix}privatemessages SET status=1,folder=5 WHERE pmid IN (#{ids}) AND uid=#{bob}")
      end
      rows, = read.call("read-state")
      env = rows.fetch("Envelope shorter")
      copy = env.fetch("recipients").find { |entry| entry["member"] == bob }
      check(env["imported_until"] == wanted.fetch("Envelope shorter") && copy["read"] && copy["labels"] == ["Private fixture folder"] && copy["inbox"] == false, "Read or folder change reset a cutoff")
      if phpbb
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{id} AND user_id IN (#{alice},#{dave})")
      elsif smf
        db.query("UPDATE {prefix}personal_messages SET deleted_by_sender=1 WHERE id_pm=#{id}")
        db.query("UPDATE {prefix}pm_recipients SET deleted=1 WHERE id_pm=#{id} AND id_member=#{dave}")
      else
        db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{ids}) AND uid IN (#{alice},#{dave})")
      end
      rows, = read.call("smaller-audience")
      env = rows.fetch("Envelope shorter")
      check(env["imported_until"] == wanted.fetch("Envelope shorter") && !env["sent"] &&
        env.fetch("recipients").select { |copy| copy["kept"] }.map { |copy| copy["member"] }.to_set == Set[bob, clare], "Deleted sender/BCC copy returned or cutoff lost")
      # A duplicate authenticated earlier elapsed cutoff must survive prune.
      elapsed = first.merge("origin" => SecureRandom.hex(16), "data" => first.fetch("data").merge("cutoff" => stamp + 1))
      unrelated_expired = BoardMove::HistoryRecord.build({ "kind" => "evidence", "table" => "report_evidences", "id" => 500,
        "time" => stamp, "expires" => stamp + 1, "data" => { "note" => "Synthetic elapsed evidence" } }, engine: "rubyboard", origin: SecureRandom.hex(16))
      db.snapshot(write: true, commit: true) do
        archive = store.call.read(writing: true)
        archive.append(elapsed)
        archive.append(unrelated_expired)
        archive.finish
      end
      rows, = read.call("elapsed")
      check(rows.fetch("Direct shorter")["imported_until"] == stamp + 1, "Earlier elapsed cutoff renewed")
      review = run.call("prune-history", key_file)
      prune = review[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing prune review")
      check(JSON.parse(review.lines.first) == { "expired" => 1 }, "Durable deadline was offered for pruning")
      run.call("prune-history", key_file, apply: prune)
      rows, = read.call("after-prune")
      check(rows.fetch("Direct shorter")["imported_until"] == stamp + 1, "Pruning restarted an expired window")
      # A watched ID which still has the old sender/date but altered content
      # must not silently obtain a new reading window. An unmistakably new
      # sender/date cannot inherit the prior letter's cutoff either.
      ids = BoardMove::NativeMailDeadline.binding!(first).fetch("ids").join(",")
      db.query("UPDATE {prefix}#{messages} SET #{subject}='Synthetic changed subject' WHERE #{pk} IN (#{ids})")
      rows, issues = read.call("changed-mail")
      check(!rows.key?("Synthetic changed subject") && !rows.key?("Direct shorter") && issues.any? { |issue| issue["kind"] == "message_deadline" && issue["reason"].include?("omitted") }, "Ambiguous same-era native letter renewed")
      db.query("UPDATE {prefix}#{messages} SET #{sent_time}=#{stamp + 90} WHERE #{pk} IN (#{ids})")
      rows, issues = read.call("reallocated")
      fresh = rows.fetch("Synthetic changed subject")
      check(fresh["imported_until"].nil? && issues.any? { |issue| issue["kind"] == "message_deadline" && issue["reason"].include?("different native letter") }, "Newly allocated letter inherited another deadline")
      puts "#{engine}: five native deadlines, short no-history omission, real CLI rollback/replay, direct/envelope form, read/folder/deletion, elapsed prune, ambiguous and reallocated IDs passed"
    end
  end
ensure
  connection.close
end
