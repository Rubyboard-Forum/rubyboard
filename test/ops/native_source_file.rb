#!/usr/bin/env ruby
# Standalone socket-only disposable native attachment rehearsal. Only clone
# stock attachment schemas; every post, member, letter and file is synthetic.
require "tmpdir"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_media"

PROFILES = { "phpbb30"=>"p30", "phpbb31"=>"p31", "phpbb32"=>"p32", "phpbb33"=>"phpbb", "mybb18"=>"mybb", "smf20"=>"s20", "smf21"=>"smf" }.freeze
MAX = 4_294_967_295
ORIGINAL = { "filename" => "Original & café.txt", "comment" => "Private original\r\n<note>" }.freeze


def check(value, error)
  raise error unless value
end

def synthetic_tables(db, engine)
  if engine.start_with?("phpbb")
    db.query("CREATE TABLE {prefix}config (config_name VARCHAR(80) PRIMARY KEY, config_value VARCHAR(255)) ENGINE=InnoDB")
    db.insert("config", config_name: "upload_path", config_value: "uploads")
    db.query("CREATE TABLE {prefix}posts (post_id INT PRIMARY KEY, post_attachment INT NOT NULL DEFAULT 0) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}topics (topic_id INT PRIMARY KEY, topic_attachment INT NOT NULL DEFAULT 0) ENGINE=InnoDB")
    db.query("CREATE TABLE {prefix}users (user_id INT PRIMARY KEY, user_avatar VARCHAR(255), user_avatar_type VARCHAR(255)) ENGINE=InnoDB")
    db.insert("posts", post_id: 10)
    db.insert("topics", topic_id: 11)
  elsif engine == "mybb18"
    db.query("CREATE TABLE {prefix}settings (name VARCHAR(80) PRIMARY KEY, value VARCHAR(255)) ENGINE=InnoDB")
    db.insert("settings", name: "uploadspath", value: "uploads")
    db.query("CREATE TABLE {prefix}posts (pid INT PRIMARY KEY, uid INT NOT NULL, visible INT NOT NULL) ENGINE=InnoDB")
    db.insert("posts", pid: 10, uid: 7, visible: 1)
    db.query("CREATE TABLE {prefix}threads (tid INT PRIMARY KEY, attachmentcount INT NOT NULL DEFAULT 0) ENGINE=InnoDB")
    db.insert("threads", tid: 11)
    db.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, avatar VARCHAR(255), avatartype VARCHAR(255)) ENGINE=InnoDB")
  else
    db.query("CREATE TABLE {prefix}settings (variable VARCHAR(80) PRIMARY KEY, value VARCHAR(255)) ENGINE=InnoDB")
    db.insert("settings", variable: "attachmentUploadDir", value: "uploads")
    db.insert("settings", variable: "currentAttachmentUploadDir", value: "1")
    db.query("CREATE TABLE {prefix}members (id_member INT PRIMARY KEY, avatar VARCHAR(255)) ENGINE=InnoDB")
  end
end

def capture(db, engine, root, mail_owners: {})
  rows = []
  BoardMove::NativeMedia.new(db, engine, root: root.to_s).read(posts: Set[10], mail_owners: mail_owners) do |kind, bytes, attrs|
    rows << [kind, bytes, attrs]
  end
  rows
end

def normal_row(id, uploaded, type: "attachment")
  row = { "type" => type, "id" => id, "post" => 10 }
  row.merge!(type == "image" ? { "alt" => "Public photo" } : { "name" => "Public report.txt", "released" => true })
  row["source_file"] = ORIGINAL.merge("uploaded" => uploaded) if uploaded
  row
end

def metadata(rows, id)
  row = rows.find { |kind, _, attrs| %w[image attachment].include?(kind) && attrs[:id] == id }
  check(row, "Missing retained post attachment #{id}")
  row.last.fetch(:source_file)
end

def test_profile(db, engine, root)
  phpbb = engine.start_with?("phpbb")
  mybb = engine == "mybb18"
  legacy = engine == "phpbb30"
  uploads = root.join("uploads").tap(&:mkdir)
  synthetic_tables(db, engine)
  image = File.binread(File.expand_path("../../public/icon.png", __dir__))
  bytes = "Synthetic plain text file\n"
  owner = { member_id: 7, post_id: 10, topic_id: 11, forum_id: 12 }
  media = BoardMove::NativeMedia.new(db, engine, root: root.to_s)
  table_key = phpbb ? "attach_id" : mybb ? "aid" : "id_attach"
  time_key = phpbb ? "filetime" : mybb ? "dateuploaded" : nil
  id_rows = -> { db.query("SELECT #{table_key} FROM {prefix}attachments ORDER BY #{table_key}").rows.flatten }
  times = -> { db.query("SELECT #{time_key} FROM {prefix}attachments ORDER BY #{table_key}").rows.flatten }
  initial_files = uploads.children
  db.snapshot(write: true) do
    media.add(normal_row(1, MAX, type: "image"), image, **owner)
    media.add(normal_row(2, 0), bytes, **owner)
  end
  media.rollback
  check(id_rows.call.empty? && uploads.children == initial_files, "Attachment rehearsal leaked files or rows")
  media = BoardMove::NativeMedia.new(db, engine, root: root.to_s)
  db.snapshot(write: true, commit: true) do
    media.add(normal_row(1, MAX, type: "image"), image, **owner)
    media.add(normal_row(2, 0), bytes, **owner)
    if legacy
      media.add(normal_row(3, 0), bytes, **owner)
      # An absent timestamp normally receives filetime-order; arrange a real
      # same-post collision between a provided and a generated timestamp.
      media.add(normal_row(4, media.instance_variable_get(:@filetime) - 4), bytes, **owner)
      media.add(normal_row(5, nil), bytes, **owner)
      check(times.call.uniq.size == 5 && times.call.first(3) == [MAX, 0, 1], "phpBB30 changed unique timestamps or kept an ambiguous slot")
      check(media.source_file_issues.map { |issue| issue["id"] } == [3, 5], "phpBB30 collision issues missing")
    elsif time_key
      check(times.call == [MAX, 0], "Native time changed")
      check(media.source_file_issues.empty?, "Unexpected timestamp substitution")
    else
      check(media.source_file_issues.map { |issue| issue["id"] } == [1, 2], "Source upload time omission on SMF not reported")
    end
  end
  photo_id, binary_id = id_rows.call.first(2)
  # The private original display metadata must never be written to public
  # native fields. Actual original names/comments are then seeded independently
  # to demonstrate source-side extraction, including binary attachments.
  names = db.query("SELECT #{phpbb ? 'real_filename,attach_comment' : 'filename'} FROM {prefix}attachments ORDER BY #{table_key}").rows.flatten
  check(names.none? { |name| name.to_s.include?("Private original") || name.to_s.include?("Original & café") }, "Source metadata leaked into native display fields")
  photo_name = "Café & photo.png"
  binary_name = "Café & report.txt"
  photo_comment = "Photo note\r\nsecond line"
  binary_comment = "Binary comment & private note"
  if phpbb
    db.update("attachments", table_key, photo_id, real_filename: CGI.escapeHTML(photo_name), attach_comment: CGI.escapeHTML(photo_comment))
    db.update("attachments", table_key, binary_id, real_filename: CGI.escapeHTML(binary_name), attach_comment: CGI.escapeHTML(binary_comment))
  else
    db.update("attachments", table_key, photo_id, filename: mybb ? photo_name : CGI.escapeHTML(photo_name))
    db.update("attachments", table_key, binary_id, filename: mybb ? binary_name : CGI.escapeHTML(binary_name))
  end
  mail_owners = {}
  if phpbb
    physical = "7_#{SecureRandom.hex(16)}"
    uploads.join(physical).binwrite(bytes)
    db.insert("attachments", post_msg_id: 7001, in_message: 1, topic_id: 0, poster_id: 7, is_orphan: 0,
      physical_filename: physical, real_filename: "Private letter.txt", attach_comment: "Letter note", extension: "txt",
      mimetype: "application/octet-stream", filesize: bytes.bytesize, filetime: 123)
    mail_owners[7001] = 7
  elsif mybb
    physical = "post_7_#{SecureRandom.hex(16)}.attach"
    uploads.join(physical).binwrite(bytes)
    db.insert("attachments", pid: 10, uid: 7, filename: "Pending & café.txt", filetype: "text/plain",
      filesize: bytes.bytesize, attachname: physical, dateuploaded: 234, visible: 0, thumbnail: "")
  else
    hash = SecureRandom.hex(20)
    id = db.insert("attachments", id_msg: 10, id_member: 0, id_folder: 1, attachment_type: 0,
      filename: CGI.escapeHTML("Pending & café.txt"), file_hash: hash, size: bytes.bytesize, mime_type: "text/plain", approved: 0)
    uploads.join("#{id}_#{hash}#{engine == 'smf21' ? '.dat' : ''}").binwrite(bytes)
  end
  captured = capture(db, engine, root, mail_owners: mail_owners)
  expected_photo = { "filename" => photo_name }
  expected_binary = { "filename" => binary_name }
  expected_photo["comment"] = photo_comment if phpbb
  expected_binary["comment"] = binary_comment if phpbb
  expected_photo["uploaded"] = MAX if time_key
  expected_binary["uploaded"] = 0 if time_key
  check(metadata(captured, photo_id) == expected_photo && metadata(captured, binary_id) == expected_binary, "Original native metadata extraction changed")
  if phpbb
    pm = captured.find { |kind, _, _| kind == "mail_file" }
    check(pm && pm.last[:time] == 123 && !pm.last.key?(:source_file), "PM metadata changed or entered post provenance")
  else
    pending = captured.find { |kind, _, attrs| kind == "attachment" && attrs[:released] == false }
    expected_pending = { "filename" => "Pending & café.txt" }
    expected_pending["uploaded"] = 234 if mybb
    check(pending && pending.last[:source_file] == expected_pending, "Pending file provenance missing")
  end
  if time_key
    # Narrow explicit time cannot be represented: continue with normal upload
    # time and an explicit issue. Then verify absent columns in both directions.
    db.query("UPDATE {prefix}attachments SET #{time_key}=0")
    db.query("ALTER TABLE {prefix}attachments MODIFY #{time_key} INT NOT NULL DEFAULT 0")
    narrowed = BoardMove::NativeMedia.new(db, engine, root: root.to_s)
    db.snapshot(write: true) do
      narrowed.add(normal_row(9, MAX), bytes, **owner)
      check(narrowed.source_file_issues.any? { |issue| issue["reason"].include?("range") }, "Narrow native time not reported")
      check(times.call.last.between?(0, 2_147_483_647), "Native upload time overflowed")
    end
    narrowed.rollback
    db.query("ALTER TABLE {prefix}attachments DROP COLUMN #{time_key}")
    reduced = capture(db, engine, root, mail_owners: mail_owners)
    check(!metadata(reduced, photo_id).key?("uploaded") && !metadata(reduced, binary_id).key?("uploaded"), "Invented upload times on reduced schema")
    if phpbb
      pm = reduced.find { |kind, _, _| kind == "mail_file" }
      check(pm && pm.last[:time].nil? && !pm.last.key?(:source_file), "Reduced PM time changed its file scope")
      db.query("ALTER TABLE {prefix}attachments DROP COLUMN attach_comment")
      no_comment = capture(db, engine, root, mail_owners: mail_owners)
      check(!metadata(no_comment, photo_id).key?("comment"), "Invented missing comment")
      check(no_comment.none? { |kind, _, _| kind == "mail_file" } && no_comment.any? { |kind, _, attrs| kind == "issue" && attrs[:kind] == "mail_file" }, "Reduced PM metadata did not fail safely")
      # Restore only stock comment column to test reduced timestamp write.
      db.query("ALTER TABLE {prefix}attachments ADD attach_comment TEXT NOT NULL DEFAULT ''")
    end
    reduced_writer = BoardMove::NativeMedia.new(db, engine, root: root.to_s)
    db.snapshot(write: true) do
      reduced_writer.add(normal_row(10, MAX), bytes, **owner)
      check(reduced_writer.source_file_issues.any? { |issue| issue["reason"].include?("cannot be represented") }, "Missing destination column not reported")
    end
    reduced_writer.rollback
  end
  puts "#{engine}: original metadata, private/public separation, time bounds, rollback and applicable reduced/held/PM cases passed"
end

template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use disposable installed synthetic templates and a private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Socket-only lab required" unless conn.query("SELECT @@skip_networking").rows == [[1]]
schema = "rb_files61_#{SecureRandom.hex(5)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  ENV["PRESERVE_POST_FILES"] = "yes"
  PROFILES.each do |engine, suffix|
    db = BoardTransfer::Database.new(conn, "#{suffix}_")
    db.query("CREATE TABLE {prefix}attachments LIKE #{template}.#{base}#{suffix}_attachments")
    db.query("ALTER TABLE {prefix}attachments ENGINE=InnoDB")
    Dir.mktmpdir("native-source-file-") { |dir| test_profile(db, engine, Pathname.new(dir).realpath) }
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
