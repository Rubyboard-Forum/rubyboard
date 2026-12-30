#!/usr/bin/env ruby
# Private signature rehearsal on freshly populated private databases. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa420 ruby test/ops/native_signature_archive.rb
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


def check(ok, error)
  raise error unless ok
end
# Only schema definitions and a few stock configuration catalog tables
# from the previous isolated synthetic fixtures are reused. New users,
# forums and every signature are created by the CLI itself.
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
    db.query("DELETE FROM {prefix}config WHERE config_name='allow_sig'")
    db.insert("config", config_name: "allow_sig", config_value: "1")
    db.query("UPDATE {prefix}config SET config_value='photos' WHERE config_name='upload_path'")
    db.query("UPDATE {prefix}config SET config_value='faces' WHERE config_name='avatar_path'")
  elsif engine.start_with?("smf")
    db.query("DELETE FROM {prefix}settings WHERE variable='signature_settings'")
    db.insert("settings", variable: "signature_settings", value: "1,300,0:")
    db.query("UPDATE {prefix}settings SET value='photos' WHERE variable='attachmentUploadDir'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE variable IN ('custom_avatar_dir','avatar_directory')")
    db.query("UPDATE {prefix}settings SET value='0' WHERE variable IN ('recycle_board','recycle_enable')")
  else
    db.query("UPDATE {prefix}settings SET value='./photos' WHERE name='uploadspath'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE name='avatardir'")
  end
end
SAFE = "Roads & hills\nCafé".freeze
ORIGINAL = "[url=https://example.invalid/path]Camera archives[/url]".freeze
LONG = "m" * 160 + " hidden ending"
HIDDEN = "This was private".freeze

def fixture(dir, stamp)
  BoardMove::Package.new(dir).write("rubyboard") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      writer = BoardTransfer::Writer.new(file, "rubyboard")
      writer.add("forum", id: 1, name: "Fixture board")
      writer.add("topic", id: 1, title: "Fixture topic", pinned: false, locked: false)
      writer.add("post", id: 1, author: 1, name: "Author1", time: stamp, body: "Synthetic public text")
      writer.finish
    end
    out.add("section", id: 1, name: "Fixture group", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    [SAFE, ORIGINAL, LONG[0, 160], "", ORIGINAL, ORIGINAL, ORIGINAL, ORIGINAL, ORIGINAL, ORIGINAL, "n" * 65_535,
      "control\0text", "z" * 65_536, "Guest original"].each_with_index do |signature, index|
      id = index + 1
      archived = { 3 => LONG, 4 => HIDDEN }[id]
      out.add("member", id: id, name: "Author#{id}", time: stamp, signature: signature,
        status: id == 14 ? "guest" : "active", **(archived ? { archived_signature: archived } : {}))
    end
  end
end

schema = "rb_signature_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles.each do |engine, suffix|
    prefix = "sig_#{suffix}_"
    db = BoardTransfer::Database.new(connection, prefix)
    clone_fixture(db, connection, template, "#{base}#{suffix}_", engine)
    table, pk, name, created, field, role, activation = case engine
    when "mybb18" then ["users", "uid", "username", "regdate", "signature", "usergroup", 2]
    when "smf20", "smf21" then ["members", "id_member", "member_name", "date_registered", "signature", "is_activated", 1]
    else ["users", "user_id", "username", "user_regdate", "user_sig", "user_type", 0]
    end
    Dir.mktmpdir("signatures-") do |dir|
      root = Pathname.new(dir).realpath
      folder = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
      media, input = folder.call("media"), folder.call("input")
      %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
      # The ordinary no-history rehearsal also writes. Give it its own
      # empty prefix, a separate media root and the same synthetic schema.
      plain_prefix = "plain_#{suffix}_"
      plain_media = folder.call("plain")
      %w[photos faces].each { |name| plain_media.join(name).mkdir(0o700) }
      clone_fixture(BoardTransfer::Database.new(connection, plain_prefix), connection, template, "#{base}#{suffix}_", engine)
      plain_env = { "DB_NAME" => schema, "PREFIX" => plain_prefix, "MEDIA_ROOT" => plain_media.to_s,
        "HISTORY_KEY_FILE" => nil, "APPLY" => nil }
      plain_output, plain_error, plain_status = Open3.capture3(plain_env, RbConfig.ruby, app.join("test/ops/native_signatures.rb").to_s, engine)
      check(plain_status.success?, "#{engine} ordinary signature rehearsal failed: #{plain_error}")
      puts plain_output
      key_file = root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      key = BoardMove::HistoryCipher.load!(key_file.to_s)
      fixture(input, Time.now.to_i - 120)
      run = lambda do |action, path, apply: nil, protected: true, reject: false|
        env = { "DB_NAME" => schema, "OFFLINE_COPY" => "yes", "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s,
          "HISTORY_KEY_FILE" => protected ? key_file.to_s : nil, "APPLY" => apply }
        output, error, status = Open3.capture3(env, cli, action, engine, path.to_s)
        check(!(output + error).match?(/Camera archives|hidden ending|This was private/), "Review exposed signature content")
        check(reject ? !status.success? && /changed/i.match?(error) : status.success?, "#{engine} CLI #{action} failed: #{error}")
        output
      end
      read = lambda do |tag|
        output = folder.call(tag)
        run.call("read", output)
        members = {}
        BoardMove::Package.new(output).each do |row|
          members[row["name"]] = row if row["type"] == "member"
          check(row["type"] != "history" || row.dig("record", "kind") != "member_signature", "Private signature exported as staff history")
        end
        members
      end
      trial = run.call("write", input, protected: false)
      check(trial.include?("Private original needs prepared history"), "No review of missing history")
      old = trial[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing earlier approval")
      run.call("prepare-history", key_file)
      db = BoardTransfer::Database.new(connection, prefix)
      empty = -> { db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows == [[1]] &&
        db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows == [[0]] }
      trial = run.call("write", input)
      approval = trial[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing approval")
      check(old != approval && empty.call, "Unbound review or trial wrote data")
      run.call("write", input, apply: old, reject: true)
      check(empty.call, "Rejected write left data")
      run.call("write", input, apply: approval)
      by_name = db.query("SELECT #{name},#{pk},#{field} FROM {prefix}#{table}").rows.to_h { |n, id, text| [n, [id, text]] }
      id = ->(n) { by_name.fetch("Author#{n}").first }
      by_name.each do |n, (_, text)|
        expected = case n
        when "Author1" then engine == "mybb18" ? SAFE : CGI.escapeHTML(SAFE)
        when "Author3" then LONG[0, 160]
        else ""
        end
        check(text == expected, "#{engine} unsafe or altered native text for #{n}")
      end
      original = read.call("initial")
      live = engine != "mybb18" # Stock group 7 does not allow signatures.
      check(original.fetch("Author1").values_at("signature", "archived_signature") == (live ? [SAFE, nil] : ["", SAFE]), "Plain text changed")
      check(original.fetch("Author3").values_at("signature", "archived_signature") == [live ? LONG[0, 160] : "", LONG], "Preview did not survive")
      { 2 => ORIGINAL, 4 => HIDDEN, 11 => "n" * 65_535 }.each do |n, wanted|
        check(original.fetch("Author#{n}").values_at("signature", "archived_signature") == ["", wanted], "Private original missing on #{engine}")
      end
      [12, 13, 14].each { |n| check(!original.dig("Author#{n}", "archived_signature"), "Invalid or guest text retained") }
      check(db.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.none? { |s| s.include?(HIDDEN) }, "Unsealed history")

      if engine == "mybb18"
        db.query("UPDATE {prefix}users SET usergroup=2 WHERE uid IN (#{id.call(1)},#{id.call(2)})")
        db.query("UPDATE {prefix}usergroups SET canusesig=1,canusesigxposts=0 WHERE gid=2")
      end
      db.update(table, pk, id.call(2), field => "My edit")
      db.update(table, pk, id.call(3), field => "")
      db.update(table, pk, id.call(5), created => 42)
      db.update(table, pk, id.call(6), role => activation)
      db.update(table, pk, id.call(7), name => "Reassigned")
      db.update(table, pk, id.call(7), real_name: "Reassigned") if engine.start_with?("smf")
      db.query("DELETE FROM {prefix}#{table} WHERE #{pk}=#{id.call(8)}")
      # Two authenticated originals are ambiguous, even if they agree.
      db.snapshot(write: true, commit: true) do
        duplicate = nil
        store = BoardMove::NativeHistoryStore.new(db, engine, key)
        store.read(writing: true) { |row| duplicate = row if row["kind"] == "member_signature" && row["member"] == id.call(9) }
        store.append(duplicate.merge("origin" => SecureRandom.hex(16)))
        store.finish
      end
      changed = read.call("changed")
      check(changed.fetch("Author2")["signature"] == "My edit" && changed.fetch("Author3")["signature"] == "", "Native edit overridden")
      %w[Author2 Author3 Author5 Author6 Reassigned Author9].each do |n|
        check(!changed.fetch(n).key?("archived_signature"), "#{engine} stale or ambiguous signature restored")
      end
      check(!changed.key?("Author8") && changed.dig("Author10", "archived_signature") == ORIGINAL, "Removed user returned or unrelated user changed")
      case engine
      when "mybb18"
        check(changed.dig("Author1", "signature") == SAFE, "Signature unavailable despite group permission")
        db.query("UPDATE {prefix}usergroups SET canusesigxposts=10 WHERE gid=2")
        db.update(table, pk, id.call(1), postnum: 10)
        check(read.call("threshold").dig("Author1", "archived_signature") == SAFE, "Signature exposed at post threshold")
        db.update(table, pk, id.call(1), postnum: 11, suspendsignature: 1, suspendsigtime: 50)
        check(read.call("ended").dig("Author1", "signature") == SAFE, "Expired suspension hid an eligible signature")
        db.query("DELETE FROM {prefix}settings WHERE name='hidesignatures'")
        columns = db.query("SHOW COLUMNS FROM {prefix}settings").rows.map(&:first)
        sample = { name: "hidesignatures", value: "1,3", description: "", optionscode: "groupselect" }
        db.insert("settings", **sample.select { |field, _| columns.include?(field.to_s) })
        check(read.call("viewers").dig("Author1", "signature") == "", "Viewer group restriction was lost")
        db.query("UPDATE {prefix}settings SET value='' WHERE name='hidesignatures'")
        db.update(table, pk, id.call(1), suspendsignature: 1, suspendsigtime: 0)
      when "smf20", "smf21"
        db.query("DELETE FROM {prefix}settings WHERE variable='signature_settings'")
        check(read.call("absent").fetch("Author1").values_at("signature", "archived_signature") == ["", SAFE], "Missing SMF setting exposed text")
        db.insert("settings", variable: "signature_settings", value: "0,300,0:")
      else
        db.query("DELETE FROM {prefix}config WHERE config_name='allow_sig'")
        check(read.call("absent").fetch("Author1").values_at("signature", "archived_signature") == ["", SAFE], "Missing phpBB setting exposed text")
        db.insert("config", config_name: "allow_sig", config_value: "0")
      end
      disabled = read.call("disabled")
      check(disabled.fetch("Author1").values_at("signature", "archived_signature") == ["", SAFE], "Disabled signature made public")
      puts "#{engine}: signatures verified, private originals, preview, disabled visibility, live edit, stale owner, duplicate, removal and rollback"
    end
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
