#!/usr/bin/env ruby
# MyBB account standing rehearsal on freshly populated private databases. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa420 ruby test/ops/mybb_account_standing.rb
# APPDIR may point to a separate private copy of the proposed release.
require "json"
require "open3"
require "tmpdir"
require "pathname"
require "set"
require "securerandom"
require "trilogy"
app = Pathname.new(ENV.fetch("APPDIR", File.expand_path("../..", __dir__))).realpath
%w[board_transfer board_transfer/database board_move board_move/package].each do |library|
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

def check(ok, error)
  raise error unless ok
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

schema = "rb_standing_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  prefix = "check_"
  engine = "mybb18"
  clone_fixture(BoardTransfer::Database.new(connection, prefix), connection, template, "#{base}mybb_")
  Dir.mktmpdir("mybb-standing-") do |dir|
    root = Pathname.new(dir).realpath
    make_dir = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
    media, input = make_dir.call("media"), make_dir.call("input")
    %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
    stamp = Time.now.to_i - 3600
    BoardMove::Package.new(input).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "rubyboard")
        writer.add("forum", id: 1, name: "Gallery")
        writer.add("topic", id: 1, title: "Test", pinned: false, locked: false)
        writer.add("post", id: 1, author: 1, name: "Probe1", time: stamp, body: "Test post")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      1.upto(252) do |id|
        out.add("member", id: id, name: "Probe#{id}", time: stamp, status: "active", signature: "")
      end
    end
    run = lambda do |action, path, apply = nil|
      env = { "DB_NAME" => schema, "PREFIX" => prefix, "OFFLINE_COPY" => "yes", "MEDIA_ROOT" => media.to_s,
        "APPLY" => apply, "RECEIPT" => nil, "HISTORY_KEY_FILE" => nil }
      output, error, status = Open3.capture3(env, cli, action, engine, path.to_s)
      check(!(output + error).match?(/Probe|coppa|moderationtime|suspendposting/i), "CLI exposed account details")
      check(status.success?, "Native #{action} failed on disposable fixture")
      output
    end
    trial = run.call("write", input)
    approval = trial[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing approval")
    run.call("write", input, approval)
    db = BoardTransfer::Database.new(connection, prefix)
    ids = db.query("SELECT username,uid FROM {prefix}users").rows.to_h { |name, uid| [name.delete_prefix("Probe").to_i, uid] }
    check(ids.keys.sort == (1..252).to_a, "Missing members")
    controls = %w[moderateposts moderationtime suspendposting suspensiontime coppauser]
    cols = -> { db.query("SHOW COLUMNS FROM {prefix}users").rows.map(&:first) }
    check((controls - cols.call).empty?, "Use a stock MyBB 1.8 schema")
    current = -> { db.query("SELECT * FROM {prefix}users ORDER BY uid").rows }
    read = lambda do |label, expected, held|
      before = current.call
      output = make_dir.call(label)
      run.call("read", output)
      check(before == current.call, "Read changed a native account")
      statuses = {}
      issues = []
      BoardMove::Package.new(output).each do |row|
        statuses[row.fetch("id")] = row.fetch("status") if row["type"] == "member"
        issues << row if row["type"] == "issue" && row["kind"] == "account_standing"
        check((row.keys & controls).empty? && (row.fetch("data", {}).keys & controls).empty?, "Exported raw controls")
        check(!%w[access_ban warning sanction].include?(row["type"]), "Created a penalty")
      end
      check(statuses.size == ids.size, "Member count changed")
      ids.each do |n, id|
        check(statuses[id] == (expected.include?(n) ? "active" : "restricted"), "#{label} incorrect claim classification for case #{n}")
      end
      check(issues.size == (held.zero? ? 0 : 1), "#{label} incorrect review notice count")
      if held.positive?
        warning = issues.fetch(0)
        check(warning["id"] == 0 && warning.fetch("reason").include?("review: #{held}.") &&
          !warning["reason"].match?(/Probe|coppa|consent|moderation|suspension|suspendposting/i), "Review notice leaked details or omitted count")
      end
    end

    read.call("disabled", [], 0)
    # Mutations below seed only the new synthetic database. The native
    # reader must neither lift an elapsed restriction nor create a penalty.
    db.query("UPDATE {prefix}users SET usergroup=2")
    read.call("clear", ids.keys, 0)
    flags = {
      2 => { moderateposts: 1 }, 3 => { moderateposts: 1, moderationtime: stamp },
      4 => { moderateposts: 1, moderationtime: stamp + 86_400 },
      5 => { suspendposting: 1 }, 6 => { suspendposting: 1, suspensiontime: stamp },
      7 => { suspendposting: 1, suspensiontime: stamp + 86_400 },
      8 => { coppauser: 1 }, 9 => { coppauser: -1 }, 10 => { moderateposts: 2 },
      11 => { suspendposting: -1 }, 12 => { moderationtime: stamp }, 13 => { suspensiontime: stamp + 86_400 },
      14 => { moderateposts: 1, suspendposting: 1 }, 251 => { coppauser: 1 }
    }
    flags.each { |n, record| db.update("users", "uid", ids.fetch(n), record) }
    db.update("users", "uid", ids[15], usergroup: 5, coppauser: 1)
    db.update("users", "uid", ids[16], usergroup: 4)
    db.update("users", "uid", ids[17], warningpoints: 3)
    eligible = ids.keys - flags.keys - [15, 16]
    read.call("mixed", eligible, flags.size)
    db.query("ALTER TABLE {prefix}users MODIFY coppauser TINYINT NULL DEFAULT 0")
    db.query("UPDATE {prefix}users SET coppauser=NULL WHERE uid=#{ids[1]}")
    read.call("null", eligible - [1], flags.size + 1)
    db.query("ALTER TABLE {prefix}users MODIFY coppauser VARCHAR(12) NULL")
    db.update("users", "uid", ids[1], coppauser: "unclear")
    read.call("text", [], ids.size - 2)
    db.query("ALTER TABLE {prefix}users DROP COLUMN coppauser")
    read.call("missing", [], ids.size - 2)
    puts "mybb18: verified 252 synthetic accounts, posting controls, consent, stale and incomplete records, private review and unchanged source"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
