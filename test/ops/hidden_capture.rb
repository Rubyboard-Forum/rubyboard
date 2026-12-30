#!/usr/bin/env ruby
# Full native read and evidence extraction on a scratch copy of a synthetic
# installed board. No existing table or media directory is changed.
# DISPOSABLE_TEST=yes PREFIX=rb_capture_ TEMPLATE_PREFIX=qa228smf_ \
#   ruby test/ops/hidden_capture.rb smf21
require "tmpdir"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

abort "Choose a disposable synthetic fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only synthetic lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Choose an unused scratch prefix" unless db.table_names.empty?
source_tables = BoardTransfer::Database.new(connection, template).table_names.reject { |name| name.start_with?("rubyboard_") }
abort "Expected a synthetic native schema with attachment storage" unless source_tables.include?("attachments")

def check(value, error)
  raise error unless value
end

def run_cli(env, *args, error: nil)
  program = File.expand_path("../../bin/forum-move", __dir__)
  out, err, status = Open3.capture3(env, program, *args)
  if error
    check(!status.success? && err.include?(error), "Expected #{error}; got #{err}")
  else
    check(status.success?, "Native CLI failed: #{err}")
  end
  out
end

smf = engine.start_with?("smf")
phpbb = engine.start_with?("phpbb")
posts, post_key, post_topic, post_board, post_author, time, body_field, post_state, topics, topic_key, settings, setting_key, setting_value, attachment_key =
  if smf
    %w[messages id_msg id_topic id_board id_member poster_time body approved topics id_topic settings variable value id_attach]
  elsif phpbb
    state = engine == "phpbb30" ? "approved" : "visibility"
    %W[posts post_id topic_id forum_id poster_id post_time post_text post_#{state} topics topic_id config config_name config_value attach_id]
  else
    %w[posts pid tid fid uid dateline message visible threads tid settings name value aid]
  end
created = []
old_key = ENV["HISTORY_KEY_FILE"]
old_media_root = ENV["MEDIA_ROOT"]
begin
  source_tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  original_posts = db.query("SELECT #{post_key},#{post_topic},#{post_board},#{post_author},#{time} FROM {prefix}#{posts} WHERE #{post_state}=1 ORDER BY #{post_key}").rows
  group = original_posts.group_by { |row| row[1] }.values.find { |rows| rows.size >= 3 }
  check(group, "Need at least three published posts in one synthetic topic")
  held, public_post = group.last(2)
  previous_state = db.query("SELECT #{post_state} FROM {prefix}#{posts} WHERE #{post_key}=#{held[0]}").rows
  check(previous_state == [[1]], "Expected a published source post")
  hidden_state = smf || engine == "phpbb30" ? 0 : phpbb ? 2 : -1
  expected_kind = hidden_state.zero? ? "pending" : "removed"
  marker = "Native historical body #{SecureRandom.hex(16)}"
  name = "Private historical specimen #{SecureRandom.hex(16)}.png"
  content = ("\x00\xffOpaque native attachment\r\n".b * 17_000) + SecureRandom.random_bytes(31)
  check(content.bytesize > BoardMove::HiddenFile::PART_BYTES, "Expected a multi-part file")
  Dir.mktmpdir("rb-hidden-capture-") do |tmp|
    tmp = File.realpath(tmp)
    media_root = File.join(tmp, "clone-media")
    upload_dir = File.join(media_root, "uploads")
    Dir.mkdir(media_root, 0o700)
    Dir.mkdir(upload_dir, 0o700)
    key = File.join(tmp, "history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key
    ENV["MEDIA_ROOT"] = media_root
    # Every fixture mutation below targets tables created under PREFIX only.
    # The independent CLI connects after these committed scratch changes.
    db.query("DELETE FROM {prefix}attachments")
    set_setting = lambda do |id, value|
      encoded = "CONVERT(X'#{value.b.unpack1('H*')}' USING utf8mb4)"
      if smf
        db.query("INSERT INTO {prefix}#{settings} (#{setting_key},#{setting_value}) VALUES ('#{id}',#{encoded}) ON DUPLICATE KEY UPDATE #{setting_value}=VALUES(#{setting_value})")
      else
        db.query("UPDATE {prefix}#{settings} SET #{setting_value}=#{encoded} WHERE #{setting_key}='#{id}'")
      end
    end
    storage_settings = smf ? %w[attachmentUploadDir custom_avatar_dir avatar_directory] : phpbb ?
      %w[upload_path avatar_path avatar_gallery_path] : %w[uploadspath avataruploadpath]
    storage_settings.each { |id| set_setting.call(id, upload_dir) }
    update = { post_state => hidden_state, body_field => marker }
    update["post_attachment"] = 1 if phpbb
    db.update(posts, post_key, held[0], update)
    if phpbb
      db.update(topics, topic_key, held[1], topic_attachment: 1)
    end
    insert_file = lambda do |post, label, bytes, approved|
      if smf
        hash = SecureRandom.hex(20)
        id = db.insert("attachments", id_msg: post[0], id_member: 0, id_folder: 1, filename: label,
          file_hash: hash, fileext: "bin", size: bytes.bytesize, mime_type: "", attachment_type: 0, approved: approved)
        physical = "#{id}_#{hash}#{engine == 'smf21' ? '.dat' : ''}"
      elsif phpbb
        physical = "#{post[3]}_#{SecureRandom.hex(16)}"
        id = db.insert("attachments", post_msg_id: post[0], topic_id: post[1], poster_id: post[3], is_orphan: 0,
          in_message: 0, physical_filename: physical, real_filename: label, attach_comment: "", mimetype: "application/octet-stream",
          filesize: bytes.bytesize, filetime: post[4], extension: "bin", thumbnail: 0)
      else
        physical = "post_#{post[3]}_#{SecureRandom.hex(16)}.attach"
        id = db.insert("attachments", pid: post[0], uid: post[3], filename: label, attachname: physical,
          filetype: "application/octet-stream", filesize: bytes.bytesize, dateuploaded: post[4], visible: approved, thumbnail: "")
      end
      File.binwrite(File.join(upload_dir, physical), bytes)
      id
    end
    hidden_id = insert_file.call(held, name, content, 0)
    db.update("attachments", attachment_key, hidden_id, attach_comment: "Private reel &amp; paper") if phpbb
    public_bytes = "An independent native public attachment.".b
    public_id = insert_file.call(public_post, "Public note.txt", public_bytes, 1)
    baseline = db.query("SELECT * FROM {prefix}attachments ORDER BY #{attachment_key}").rows
    baseline_posts = db.query("SELECT #{post_key},#{post_state},#{body_field} FROM {prefix}#{posts} ORDER BY #{post_key}").rows
    cli_env = { "PREFIX" => prefix, "MEDIA_ROOT" => media_root, "OFFLINE_COPY" => "yes", "HISTORY_KEY_FILE" => key,
      "PRESERVE_HIDDEN_FILES" => "yes", "PRESERVE_POST_FILES" => "no", "PRESERVE_MAIL_FILES" => "no", "PRESERVE_IMAGE_ORIGINALS" => "no" }
    transfer = File.join(tmp, "captured")
    Dir.mkdir(transfer, 0o700)
    run_cli(cli_env, "read", engine, transfer)
    package = BoardMove::Package.new(transfer)
    history, media = [], []
    package.each do |row|
      history << row.fetch("record") if row["type"] == "history"
      media << row if BoardMove::Package::MEDIA.include?(row["type"])
    end
    parent = history.find { |row| row["kind"] == expected_kind && row["id"] == held[0] }
    check(parent && parent.dig("data", body_field) == marker && !parent.key?("post"), "Exact hidden parent body or reference not captured")
    header = history.select { |row| row["kind"] == BoardMove::HiddenFile::HEAD }
    check(header.size == 1, "Expected exactly one native hidden-file header, got #{header.size}")
    header = header.first
    check(header["id"] == hidden_id && header["origin"] == parent["origin"] && header.dig("data", "parent_id") == held[0] &&
      header.dig("data", "parent_kind") == expected_kind && header.dig("data", "name") == name && header.dig("data", "sha256") == Digest::SHA256.hexdigest(content) &&
      header.dig("data", "parts") > 1, "Wrong authenticated header, linkage or byte checksum")
    check(media.none? { |row| row["id"] == hidden_id && %w[image attachment].include?(row["type"]) || row["post"] == held[0] },
      "Hidden attachment or body was released as ordinary media")
    public_file = media.find { |row| row["type"] == "attachment" && row["id"] == public_id && row["post"] == public_post[0] }
    check(public_file && package.bytes(public_file) == public_bytes, "Independent public file omitted or changed")
    discussion_posts = []
    BoardTransfer::Reader.new(package.discussions).each { |row| discussion_posts << row if row["type"] == "post" }
    check(discussion_posts.none? { |row| row["id"] == held[0] || row["body"].include?(marker) } && discussion_posts.any? { |row| row["id"] == public_post[0] },
      "Hidden native body entered public discussion or retained post disappeared")
    raw_records = File.binread(File.join(transfer, "records.jsonl"))
    check(!raw_records.include?(name.b) && !raw_records.include?(marker.b) && !raw_records.include?(Base64.strict_encode64(content.byteslice(0, 60))),
      "Protected evidence appears as plaintext in the package")
    output = File.join(tmp, "reviewed.bin")
    run_cli(cli_env.merge("HIDDEN_FILE" => "#{header.fetch('origin')}:#{hidden_id}"), "extract-hidden-file", transfer, output)
    check(File.binread(output) == content && (File.stat(output).mode & 0o077).zero?, "Actual extraction changed the bytes or created a nonprivate file")
    check(!header.fetch("data").key?("source_file"), "Earlier details captured without the second opt-in")
    complete = File.join(tmp, "with-details")
    Dir.mkdir(complete, 0o700)
    run_cli(cli_env.merge("PRESERVE_POST_FILES" => "yes"), "read", engine, complete)
    detailed = []
    BoardMove::Package.new(complete).each do |row|
      detailed << row["record"] if row["type"] == "history" && row.dig("record", "kind") == BoardMove::HiddenFile::HEAD
    end
    expected = { "filename" => name }
    expected["uploaded"] = held[4] unless smf
    expected["comment"] = "Private reel & paper" if phpbb
    check(detailed.one? && BoardMove::HiddenFile.source_file(detailed.first["data"]) == expected,
      "Protected upload details missing or changed")
    raw = File.binread(File.join(complete, "records.jsonl"))
    check(!raw.include?(name.b) && !raw.include?("Private reel"), "Hidden file details were exposed in plaintext")
    puts "#{engine}: original hidden file details verified with both opt-ins and absent with only file retention"
    # Initial capture requires a distinct opt-in. The protected parent can
    # still be returned when its file is deliberately left at the source.
    disabled = File.join(tmp, "text-only")
    Dir.mkdir(disabled, 0o700)
    run_cli(cli_env.merge("PRESERVE_HIDDEN_FILES" => "no"), "read", engine, disabled)
    text_only = []
    BoardMove::Package.new(disabled).each { |row| text_only << row.fetch("record") if row["type"] == "history" }
    check(text_only.any? { |row| row["id"] == held[0] && row["kind"] == expected_kind } &&
      text_only.none? { |row| [BoardMove::HiddenFile::HEAD, BoardMove::HiddenFile::PART].include?(row["kind"]) }, "Opt-out did not exclude hidden files")
    no_key = File.join(tmp, "no-key")
    Dir.mkdir(no_key, 0o700)
    run_cli(cli_env.merge("HISTORY_KEY_FILE" => nil), "read", engine, no_key, error: "Set HISTORY_KEY_FILE")
    check(Dir.empty?(no_key), "Rejected capture left a partial package")
    check(db.query("SELECT * FROM {prefix}attachments ORDER BY #{attachment_key}").rows == baseline &&
      db.query("SELECT #{post_key},#{post_state},#{body_field} FROM {prefix}#{posts} ORDER BY #{post_key}").rows == baseline_posts,
      "Native read or extraction modified the fixture")
  end
  puts "#{engine}: actual native read, encrypted #{expected_kind} body and multipart file, opaque extraction, public isolation, opt-out and no-key rejection"
ensure
  ENV["HISTORY_KEY_FILE"] = old_key
  ENV["MEDIA_ROOT"] = old_media_root
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
