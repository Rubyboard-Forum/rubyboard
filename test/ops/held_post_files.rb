#!/usr/bin/env ruby
# Set DB_SOCKET, DB_NAME and DB_USER for a socket-only disposable MariaDB.
# TEMPLATE_PREFIX refers to a matching stock schema. No source rows are copied.
# DISPOSABLE_TEST=yes PREFIX=heldpost<unused>_ ruby test/ops/held_post_files.rb mybb18
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_media"

engine = ARGV.fetch(0)
abort "Choose a disposable SMF or MyBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21 mybb18].include?(engine)
prefix, template, socket = ENV.fetch("PREFIX"), ENV.fetch("TEMPLATE_PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a fresh heldpost prefix on a local socket" unless /\Aheldpost[a-z0-9]{1,20}_\z/.match?(prefix) &&
  /\A[A-Za-z0-9_]{1,34}\z/.match?(template) && socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

mybb = engine == "mybb18"
previous = ENV["PRESERVE_POST_FILES"]
created = []
begin
  db.query("CREATE TABLE {prefix}attachments LIKE #{template}attachments")
  created << "attachments"
  db.query("ALTER TABLE {prefix}attachments ENGINE=InnoDB")
  tables = if mybb
    { "posts" => "pid INT PRIMARY KEY, uid INT, visible INT", "users" => "uid INT PRIMARY KEY, avatar TEXT, avatartype TEXT",
      "settings" => "name VARCHAR(80) PRIMARY KEY, value TEXT" }
  else
    { "members" => "id_member INT PRIMARY KEY, avatar TEXT", "settings" => "variable VARCHAR(80) PRIMARY KEY, value TEXT" }
  end
  tables.each do |name, columns|
    db.query("CREATE TABLE {prefix}#{name} (#{columns}) ENGINE=InnoDB")
    created << name
  end
  Dir.mktmpdir("held-posts") do |dir|
    root = Pathname.new(dir).realpath
    uploads = root.join("uploads").tap(&:mkdir)
    db.snapshot(write: true) do
      if mybb
        db.insert("settings", name: "uploadspath", value: "uploads")
        db.insert("posts", pid: 10, uid: 7, visible: 1)
        db.insert("posts", pid: 20, uid: 7, visible: 1) # Outside the chosen forums.
        db.insert("posts", pid: 30, uid: 7, visible: -2)
      else
        db.insert("settings", variable: "attachmentUploadDir", value: "uploads")
      end
      seed = lambda do |id, post: 10, state: 0, bytes: "binary", name: "Report.txt", size: bytes.bytesize, type: 0|
        mime = name.end_with?(".png") ? "image/png" : "text/plain"
        if mybb
          path = "post_7_123_#{SecureRandom.hex(16)}.attach"
          db.insert("attachments", aid: id, pid: post, uid: 7, filename: name, filetype: mime, filesize: size,
            visible: state, attachname: path, dateuploaded: 123, thumbnail: "")
        else
          hash = SecureRandom.hex(20)
          path = "#{id}_#{hash}#{engine == 'smf21' ? '.dat' : ''}"
          db.insert("attachments", id_attach: id, id_msg: post, id_member: 0, id_folder: 1,
            attachment_type: type, filename: CGI.escapeHTML(name), file_hash: hash, size: size, mime_type: mime, approved: state)
        end
        file = uploads.join(path)
        file.binwrite(bytes) if bytes
        file
      end
      approved = seed.call(1, state: 1)
      photo = File.binread(File.expand_path("../../public/icon.png", __dir__))
      seed.call(2, name: "Café & draft.png", bytes: photo)
      seed.call(3, name: "Program.exe", bytes: "MZ\0opaque")
      seed.call(4, post: 20, bytes: nil, size: 10)
      seed.call(5, post: 0)
      seed.call(6, state: 2)
      seed.call(7, size: 777)
      seed.call(8, bytes: nil, size: 12)
      File.symlink(approved, seed.call(9, bytes: nil, size: 6))
      if mybb
        draft = seed.call(10, post: 30, state: 1, bytes: "draft")
        seed.call(11, post: 30)
        File.link(draft, seed.call(12, bytes: nil, size: 5))
      else
        seed.call(10, type: 3) # A native thumbnail is not another file.
      end
      (20..147).each { |id| seed.call(id, post: 0, bytes: nil, size: 10) }
      seed.call(148, bytes: "Last page")

      read = lambda do |mode, posts = Set[10]|
        ENV["PRESERVE_POST_FILES"] = mode
        rows = []
        BoardMove::NativeMedia.new(db, engine, root: root.to_s).read(posts: posts, draft_owners: { 30 => 7 }) do |kind, bytes, attrs|
          rows << [kind, bytes, attrs]
        end
        rows
      end
      ordinary = read.call(nil)
      raise "Changed default behavior" unless ordinary == read.call("no") && ordinary == read.call("yes", nil)
      baseline = ordinary.reject { |kind, _, _| kind == "issue" }
      raise "Unapproved bytes exported by default" unless baseline.map { |kind, _, attrs| [kind, attrs[:id]] }.sort ==
        (mybb ? [["attachment", 1], ["draft_file", 10]] : [["attachment", 1]])
      rows = read.call("yes")
      kept = rows.reject { |kind, _, _| kind == "issue" }
      raise "Public or draft output changed" unless kept.first(baseline.size) == baseline
      expected = [[2, photo, "Café & draft.png"], [3, "MZ\0opaque", "Program.exe"], [148, "Last page", "Report.txt"]]
      raise "Unsafe, changed, repeated or missing held file" unless kept.drop(baseline.size) == expected.map { |id, bytes, name|
        source_file = { "filename" => name }
        source_file["uploaded"] = 123 if mybb
        ["attachment", bytes, { id: id, post: 10, name: name, released: false, downloads: 0, source_file: source_file }]
      }
      warnings = rows.filter_map { |kind, _, attrs| attrs if kind == "issue" }
      raise "Repetitive warnings" unless warnings.map { |attrs| attrs[:id] }.uniq.size == warnings.size
      reasons = warnings.to_h { |attrs| [attrs[:id], attrs[:reason]] }
      raise "Missing decision" unless [2, 3, 148].all? { |id| reasons.fetch(id).include?("on hold") }
      raise "Excluded files were read" unless reasons.fetch(4).include?("retained") && reasons.fetch(5).include?("orphaned")
      raise "Invalid file metadata accepted" unless reasons.fetch(6).include?("approval") && reasons.fetch(7).include?("size") &&
        reasons.key?(8) && reasons.key?(9)
      if mybb
        raise "Draft alias not rejected" unless reasons.fetch(11).include?("draft") && reasons.fetch(12).include?("draft")
      end
    end
  end
  puts "#{engine}: held post files, opaque PNG, pending state, exclusions, draft isolation and paging passed"
ensure
  ENV["PRESERVE_POST_FILES"] = previous
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
