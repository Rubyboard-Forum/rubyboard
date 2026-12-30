#!/usr/bin/env ruby
# Run twice, each time on a separate newly installed stock MyBB 1.8 clone
# with one synthetic SmokeAdmin and an unused uploads directory. Export
# DB_SOCKET, DB_NAME, DB_USER, PREFIX and MYBB_ROOT for the selected clone.
# PHP_BIN and DB_PASSWORD_FILE are optional.
#   DISPOSABLE_TEST=yes ruby test/ops/mybb_draft_files.rb mybb18 default
#   DISPOSABLE_TEST=yes ruby test/ops/mybb_draft_files.rb mybb18 accept
# Each run rehearses both policies and commits only the chosen one.
require "tmpdir"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_media"

abort "Choose a disposable MyBB clone and a commit policy" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ARGV.size == 2 && ARGV.first == "mybb18" && %w[default accept].include?(ARGV.last)
accept = ARGV.last == "accept"
prefix = ENV.fetch("PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use a dedicated prefix and local socket" unless /\A[A-Za-z0-9_]{1,28}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
APP = Pathname.new(ENV.fetch("MYBB_ROOT")).realpath
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
admin = ENV.fetch("MYBB_TEST_ADMIN", "SmokeAdmin")

def page(actor, entry, query = "")
  script = File.expand_path("mybb_application_request.php", __dir__)
  html, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), script, actor, entry, query)
  raise "MyBB request failed for #{entry}" unless status.success? && !(html.b + err.b).match?(/Fatal error|Uncaught Error|internal SQL error/i)
  html.b
end

def bridge(action, dir, policy: nil, apply: nil, changed: false)
  command = File.expand_path("../../bin/forum-move", __dir__)
  env = { "OFFLINE_COPY" => "yes", "MEDIA_ROOT" => APP.to_s, "APPLY" => apply,
    "MYBB_DRAFT_COUNTS" => policy, "RECEIPT" => nil, "HISTORY_KEY_FILE" => nil }
  out, err, status = Open3.capture3(env, command, action, "mybb18", dir.to_s)
  if changed
    raise "Accepted changed approval or failed for another reason" unless !status.success? && err.include?("Input or destination changed")
  else
    raise err unless status.success?
  end
  raise "Private contents in operator output" if (out + err).match?(/OwnerTopic|OwnerReply|secretbytes|unpublishedword/)
  out
end

def counts(db)
  %w[forums users threads posts attachments].map { |table| db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.first.first }
end

abort "Use a newly installed synthetic clone" unless db.query("SELECT username FROM {prefix}users").rows == [[admin]] &&
  counts(db).last(3) == [0, 0, 0] && APP.join("uploads").realpath == APP.join("uploads") && APP.glob("uploads/**/*.attach").empty?
page(admin, "index.php")
db.table_names.each do |table|
  engine = db.query("SELECT engine FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.first.first
  db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB") unless engine == "InnoDB"
end
before = counts(db)
initial_files = APP.glob("uploads/**/*", File::FNM_DOTMATCH).sort
stamp = Time.now.to_i - 300
files = { "OwnerTopic.txt" => "firstsecretbytes\0\xff".b, "OwnerReply.txt" => "replysecretbytes\0\xfe".b }

Dir.mktmpdir("mybb-draft-files-") do |dir|
  input, output = %w[input output].map { |name| Pathname.new(dir).realpath.join(name).tap { |path| path.mkdir(0o700) } }
  package = BoardMove::Package.new(input)
  package.write("rubyboard") do |writer|
    BoardTransfer.new_file(package.discussions) do |out|
      discussions = BoardTransfer::Writer.new(out, "rubyboard")
      discussions.add("forum", id: 1, name: "Open fixture")
      discussions.add("topic", id: 1, title: "Public control", pinned: false, locked: false)
      discussions.add("post", id: 1, author: 2, name: "FilePeer", time: stamp, body: "Visible")
      discussions.finish
    end
    writer.add("section", id: 1, name: "Club", position: 1)
    writer.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "inherit")
    %w[FileWriter FilePeer].each_with_index do |name, index|
      writer.add("member", id: index + 1, name: name, time: stamp, signature: "", email: nil, status: "active")
    end
    # Draft id 1 collides with live post 1. Files precede their parents.
    files.each_with_index do |(name, bytes), index|
      writer.image("draft_file", bytes, id: index + 1, draft: index + 1, name: name, released: true, time: stamp + 3)
      writer.image("draft_file", "held", id: index + 3, draft: index + 1, name: "Held.txt", released: false, time: stamp + 3)
      writer.image("draft_file", "MZunsafe", id: index + 5, draft: index + 1, name: "Unsafe.txt", released: true, time: stamp + 3)
    end
    [0, 1].each do |topic|
      writer.add("draft", id: topic + 1, member: 1, forum: 1, topic: topic, time: stamp + 1, markup: "plain",
        subject: topic.zero? ? "New" : "Response", body: "unpublishedword #{topic}")
    end
  end

  approval = {}
  [nil, "yes", "accept"].each do |policy|
    report = bridge("write", input, policy: policy)
    approval[policy] = report[/APPLY=([0-9a-f]{64})/, 1] || raise("Missing approval")
    warning = policy == "accept" ? "Restoring a reply file by request" : "Reply file held"
    raise "Missing count warning" unless report.include?(warning) && report.include?("public thread attachment count")
    raise "Held file bypass" unless report.scan("source quarantine").size == 2 && report.scan("executable draft file").size == 2
  end
  raise "Only exact opt-in may change policy" unless approval[nil] == approval["yes"] && approval[nil] != approval["accept"]
  bridge("write", input, policy: "accept", apply: approval.fetch(nil), changed: true)
  bridge("write", input, apply: approval.fetch("accept"), changed: true)
  raise "Rehearsal left private rows" unless counts(db) == before
  raise "Rehearsal left private files" unless APP.glob("uploads/**/*", File::FNM_DOTMATCH).sort == initial_files
  policy = "accept" if accept
  bridge("write", input, policy: policy, apply: approval.fetch(policy))
  expected = accept ? files : files.slice("OwnerTopic.txt")
  author = db.query("SELECT uid FROM {prefix}users WHERE username='FileWriter'").rows.first.first
  attachments = db.query(<<~SQL).rows
    SELECT a.aid,a.filename,a.attachname,a.uid,a.visible,p.pid,p.uid,p.visible,t.visible
    FROM {prefix}attachments a JOIN {prefix}posts p ON p.pid=a.pid JOIN {prefix}threads t ON t.tid=p.tid
  SQL
  raise "Unreviewed or missing files" unless attachments.map { |row| row[1] }.sort == expected.keys.sort &&
    APP.glob("uploads/**/*.attach").size == expected.size
  owners = {}
  attachments.each do |aid, name, physical, uid, visible, pid, owner, state, parent|
    raise "Attachment became public" unless [uid, visible, owner, state, parent] ==
      [author, 1, author, -2, name == "OwnerTopic.txt" ? -2 : 1]
    raise "Physical bytes changed" unless APP.join("uploads", physical).binread == expected.fetch(name)
    owners[pid] = author
  end

  bridge("read", output)
  returned = BoardMove::Package.new(output)
  restored = {}
  returned.each do |row|
    raise "Private file returned as public" if %w[image attachment].include?(row["type"])
    next unless row["type"] == "draft_file"
    raise "File released on reimport" unless row["released"] == false && owners.key?(row["draft"])
    restored[row["name"]] = returned.bytes(row)
  end
  raise "Read-back changed private files" unless restored == expected

  # A malformed export must not reassign the file to another account, or
  # emit it as a public attachment through an alternate physical name.
  scan = lambda do |mapping|
    records = []
    BoardMove::NativeMedia.new(db, "mybb18", root: APP.to_s).read(draft_owners: mapping) do |kind, bytes, attrs|
      records << [kind, attrs[:id], bytes]
    end
    records
  end
  other = db.query("SELECT uid FROM {prefix}users WHERE username='FilePeer'").rows.first.first
  live = db.query("SELECT pid FROM {prefix}posts WHERE visible=1").rows.first.first
  aid, _, physical, _, _, pid = attachments.first
  original = APP.join("uploads", physical)
  alternate = APP.join("uploads", "fixture-#{SecureRandom.hex(12)}.attach")
  File.link(original, alternate)
  begin
    db.snapshot(write: true) do
      public_ids = ["./#{physical}", alternate.basename.to_s].map do |path|
        db.insert("attachments", uid: other, pid: live, filename: "Public.txt", attachname: path,
          filetype: "text/plain", filesize: original.size, dateuploaded: stamp, visible: 1)
      end
      records = scan.call(owners)
      raise "Draft alias became public" if records.any? { |kind, _, _| %w[attachment image].include?(kind) }
      raise "Shared file did not produce issues" unless public_ids.all? { |id| records.include?(["issue", id, nil]) }
      raise "Private copy lost" unless records.include?(["draft_file", aid, original.binread])
      raise "Missing draft accepted" unless scan.call({}).include?(["issue", aid, nil])
      db.update("attachments", "aid", aid, uid: other)
      raise "Wrong draft owner accepted" unless scan.call(owners).include?(["issue", aid, nil])
      db.update("attachments", "aid", aid, uid: author)
      db.insert("attachments", uid: author, pid: pid, filename: "Duplicate.txt", attachname: physical,
        filetype: "text/plain", filesize: original.size, dateuploaded: stamp, visible: 1)
      raise "Ambiguous private references accepted" unless scan.call(owners).include?(["issue", aid, nil])
    end
  ensure
    alternate.unlink
  end

  # Grant only the synthetic login required for the native ownership checks.
  db.query("UPDATE {prefix}users SET usergroup=2 WHERE username IN ('FileWriter','FilePeer')")
  attachments.each do |aid, name, _, _, _, pid|
    ["aid=#{aid}", "pid=#{pid}"].each do |query|
      raise "Author lost access" unless page("FileWriter", "attachment.php", query) == expected.fetch(name)
      ["FilePeer", admin, "guest"].each do |actor|
        body = page(actor, "attachment.php", query)
        raise "Draft exposed to #{actor}" if body.include?("secretbytes") || body.include?(name)
      end
    end
  end
end
puts "MyBB draft-file approval, rollback, access and private read-back passed (#{ARGV.last})."
