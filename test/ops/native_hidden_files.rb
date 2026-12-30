#!/usr/bin/env ruby
# Use a synthetic forum_move fixture with three or more posts in two topics.
# DISPOSABLE_TEST=yes PREFIX=rb_hidden_check_ TEMPLATE_PREFIX=qa228smf_ \
#   ruby test/ops/native_hidden_files.rb smf21
require "tmpdir"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_media"
require_relative "../../lib/board_move/native_hidden_files"
require_relative "../../lib/board_move/phpbb_history"
require_relative "../../lib/board_move/smf_history"
require_relative "../../lib/board_move/mybb_history"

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

def check(value, error)
  raise error unless value
end

smf = engine.start_with?("smf")
phpbb = engine.start_with?("phpbb")
legacy = engine == "phpbb30"
posts, post_key, post_topic, post_board, post_visible, topics, topic_key, topic_visible, settings, fields, attachment_key, tables = if smf
  [*%w[messages id_msg id_topic id_board approved topics id_topic approved settings], %w[id_msg id_topic id_board id_member poster_time], "id_attach", %w[attachments messages topics boards members settings]]
elsif phpbb
  state = legacy ? "approved" : "visibility"
  [*%W[posts post_id topic_id forum_id post_#{state} topics topic_id topic_#{state} config], %w[post_id topic_id forum_id poster_id post_time], "attach_id", %w[attachments posts topics forums users config]]
else
  [*%w[posts pid tid fid visible threads tid visible settings], %w[pid tid fid uid dateline], "aid", %w[attachments posts threads forums users settings]]
end
setting_key, setting_value = phpbb ? %w[config_name config_value] : smf ? %w[variable value] : %w[name value]
created = []
begin
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  historical = phpbb ? BoardMove::PhpbbHistory : smf ? BoardMove::SmfHistory : BoardMove::MybbHistory
  Dir.mktmpdir("rb-hidden-files-") do |root|
    root = File.realpath(root)
    files = File.join(root, "uploads")
    Dir.mkdir(files)
    db.snapshot(write: true, commit: false) do
      # Scratch tables alone receive these changes, and all test payloads live
      # in a temporary directory, never in the template's actual storage.
      db.query("DELETE FROM {prefix}attachments")
      set_setting = lambda do |key, value|
        encoded = "CONVERT(X'#{value.b.unpack1('H*')}' USING utf8mb4)"
        if smf
          db.query("INSERT INTO {prefix}#{settings} (#{setting_key},#{setting_value}) VALUES ('#{key}',#{encoded}) ON DUPLICATE KEY UPDATE #{setting_value}=VALUES(#{setting_value})")
        else
          db.query("UPDATE {prefix}#{settings} SET #{setting_value}=#{encoded} WHERE #{setting_key}='#{key}'")
        end
      end
      if smf
        %w[attachmentUploadDir custom_avatar_dir avatar_directory].each { |key| set_setting.call(key, files) }
      elsif phpbb
        %w[upload_path avatar_path avatar_gallery_path].each { |key| set_setting.call(key, files) }
      else
        %w[uploadspath avataruploadpath].each { |key| set_setting.call(key, files) }
      end
      original = db.query("SELECT #{fields.join(',')} FROM {prefix}#{posts} WHERE #{post_visible}=1 ORDER BY #{post_key}").rows
      grouped = original.group_by { |row| row[1] }
      group = grouped.values.find { |rows| rows.size >= 3 }
      inherited = original.find { |row| row[1] != group&.first&.[](1) }
      check(group && inherited, "Need two synthetic topics with at least three posts in one")
      pending, removed, public_post = group.take(3)
      db.update(topics, topic_key, inherited[1], topic_visible => 0)
      db.update(posts, post_key, pending[0], post_visible => 0)
      removed_state = smf || legacy ? 0 : phpbb ? 2 : -1
      db.update(posts, post_key, removed[0], post_visible => removed_state)
      parents_for = lambda do
        accepted = {}
        historical.new(db, engine).read(issue: ->(*) {}) do |row|
          next unless %w[removed pending].include?(row["kind"])
          full = BoardMove::HistoryRecord.build(row, engine: engine, origin: "a" * 32)
          accepted[full.fetch("id")] = BoardMove::HiddenFile.parent_reference(full)
        end
        accepted
      end
      parents = parents_for.call
      check(parents.keys.sort == [pending, removed, inherited].map(&:first).sort, "Unexpected accepted hidden parents")
      body = "Untrusted photo-like document\x00\xff\x01".b
      # Three good rows exercise explicit/inherited hidden state; the .png
      # metadata is deliberately false so success proves no decoder was used.
      insert = lambda do |post, name, bytes, state: 1, physical: nil, declared: nil, extra: {}|
        id = if smf
          hash = SecureRandom.hex(20)
          id = db.insert("attachments", { id_msg: post[0], id_member: 0, id_folder: 1, filename: name,
            file_hash: hash, fileext: "png", size: declared || bytes.bytesize, mime_type: "image/png", attachment_type: 0, approved: state }.merge(extra))
          physical ||= "#{id}_#{hash}#{engine == 'smf21' ? '.dat' : ''}"
          id
        elsif phpbb
          physical ||= "#{post[3]}_#{SecureRandom.hex(16)}"
          db.insert("attachments", { post_msg_id: post[0], topic_id: post[1], poster_id: post[3], is_orphan: 0,
            in_message: 0, physical_filename: physical, real_filename: name, attach_comment: "", mimetype: "application/octet-stream",
            filesize: declared || bytes.bytesize, filetime: post[4], extension: "bin", thumbnail: 0 }.merge(extra))
        else
          physical ||= "post_#{post[3]}_#{SecureRandom.hex(16)}.attach"
          db.insert("attachments", { pid: post[0], uid: post[3], filename: name, attachname: physical,
            filetype: "application/octet-stream", filesize: declared || bytes.bytesize, dateuploaded: post[4], visible: state, thumbnail: "" }.merge(extra))
        end
        path = File.join(files, physical)
        File.binwrite(path, bytes) unless File.exist?(path)
        [id, path]
      end
      accepted = [insert.call(pending, "Pending &amp; photo.png", body, state: 0),
        insert.call(inherited, "Inherited photo.png", body + "one"), insert.call(removed, "Retained.bin", body + "two")]
      legitimate = insert.call(public_post, "Public note.txt", "Independent public file".b)
      shared, shared_path = insert.call(pending, "Shared evidence.bin", "Shared historical bytes".b)
      if smf
        alias_file, alias_path = insert.call(public_post, "Alias.bin", "Shared historical bytes".b)
        File.unlink(alias_path)
        File.link(shared_path, alias_path)
      else
        alias_file, = insert.call(public_post, "Alias.bin", "Shared historical bytes".b, physical: File.basename(shared_path))
      end
      wrong_size, = insert.call(pending, "Wrong size.bin", "one".b, declared: 99)
      missing, missing_path = insert.call(pending, "Missing.bin", "missing".b)
      File.unlink(missing_path)
      symlink, symlink_path = insert.call(pending, "Symlink.bin", "untrusted".b)
      File.unlink(symlink_path)
      File.symlink(legitimate.last, symlink_path)
      collision = if phpbb
        insert.call(pending, "PM collision.bin", "Private message fixture".b, extra: { in_message: 1, topic_id: 0 }).first
      elsif smf
        insert.call(pending, "Thumbnail.bin", "Thumbnail derivative".b, extra: { attachment_type: 2 }).first
      else
        insert.call(pending, "Invalid attachment state.bin", "Unknown state".b, state: -1).first
      end
      invalid_context, = if phpbb
        insert.call(pending, "Wrong topic.bin", "Wrong topic".b, extra: { topic_id: 0 })
      elsif smf
        insert.call(pending, "Malformed avatar.bin", "Wrong type".b, extra: { id_member: 77 })
      else
        insert.call(pending, "Orphan.bin", "Invalid post link".b, extra: { pid: 0 })
      end
      issues = []
      media = BoardMove::NativeMedia.new(db, engine, root: root)
      reader = BoardMove::NativeHiddenFiles.new(db, engine, issue: ->(*args) { issues << args })
      reader.prepare(media, parents)
      ordinary = []
      media.read(posts: Set[public_post[0]]) { |kind, bytes, attrs| ordinary << [kind, bytes, attrs] }
      check(ordinary.select { |kind, _, _| %w[image attachment mail_file draft_file].include?(kind) }.map { |_, _, attrs| attrs[:id] } == [legitimate.first],
        "Ordinary media included hidden or shared bytes")
      check(ordinary.any? { |kind, _, attrs| kind == "issue" && attrs[:id] == alias_file && attrs[:reason].include?("restricted historical evidence") },
        "Hidden alias not rejected before ordinary media decode")
      extracted = []
      reader.each_file(media, parents) { |parent, id, name, bytes| extracted << [parent, id, name, bytes] }
      check(extracted.map { |_, id, _, _| id }.sort == accepted.map(&:first).sort, "Wrong historical attachment set #{extracted.map { |_, id, _, _| id }}")
      expected = [body, body + "one", body + "two"]
      accepted.each_with_index do |(id, _), n|
        row = extracted.find { |_, file, _, _| file == id }
        check(row[0].equal?(parents.fetch([pending, inherited, removed][n][0])) && row[3] == expected[n], "Wrong parent or original opaque bytes")
      end
      check(extracted.find { |_, id, _, _| id == accepted.first.first }[2] == (smf || phpbb ? "Pending & photo.png" : "Pending &amp; photo.png"), "Filename encoding changed")
      excluded = [shared, wrong_size, missing, symlink]
      excluded << collision unless phpbb || smf
      excluded << invalid_context if phpbb || smf
      check(excluded.all? { |id| issues.any? { |kind, issue_id, _| kind == "hidden_file" && issue_id == id } }, "Missing omission issues")
      # Files changed after prepare fail closed, including same-size swaps.
      File.binwrite(accepted.last.last, "Z" * expected.last.bytesize)
      changed = []
      reader.each_file(media, parents) { |_, id, _, _| changed << id }
      check(changed.sort == accepted.take(2).map(&:first).sort, "File changed after preparation was retained")
      # The native SMF recycle board has different actual/original topic IDs.
      if smf
        db.update(topics, topic_key, inherited[1], approved: 1, id_previous_board: public_post[2], id_previous_topic: public_post[1])
        set_setting.call("recycle_board", inherited[2].to_s)
        set_setting.call("recycle_enable", "0")
        recycled = parents_for.call.fetch(inherited[0])
        check(recycled["kind"] == "removed" && recycled.dig("original", "forum") == public_post[2], "Recycled identity not distinct")
        read_recycled = []
        next_media = BoardMove::NativeMedia.new(db, engine, root: root)
        recycle_parent = { inherited[0] => recycled }
        reader.prepare(next_media, recycle_parent)
        reader.each_file(next_media, recycle_parent) { |parent, id, _, _| read_recycled << [parent, id] }
        check(read_recycled == [[recycled, accepted[1].first]], "Recycled attachment omitted or linked to wrong topic")
      end
    end
  end
  puts "#{engine}: explicit/inherited hold, opaque originals, malformed parents, aliases, missing/changed files, published control; native rollback"
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
