#!/usr/bin/env ruby
require "cgi"
require "json"
require "open3"
require "securerandom"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_inline_photos"

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb" }
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose a disposable synthetic schema and private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
stock_dirs = JSON.parse(ENV.fetch("PHPBB_STOCK_ROOTS"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Private socket-only laboratory required" unless connection.query("SELECT @@skip_networking").rows == [[1]]

def check(value, error)
  raise error unless value
end

def stock(engine, root, entries)
  output, errors, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "error_reporting=8191",
    File.join(__dir__, "phpbb_post_checksum.php"), root, engine, stdin_data: JSON.generate(entries))
  check(status.success?, "Stock checksum harness failed: #{errors}")
  JSON.parse(output)
end

def verify_stock(engine, root, db, posts)
  entries = posts.map do |id, submitted|
    stored, uid, checksum = db.query("SELECT post_text,bbcode_uid,post_checksum FROM {prefix}posts WHERE post_id=#{id}").rows.fetch(0)
    { "stored" => stored, "uid" => uid, "submitted" => submitted, "checksum" => checksum }
  end
  stock(engine, root, entries).zip(entries).each do |actual, expected|
    check(actual.fetch("checksum") == expected.fetch("checksum"), "Stock edit checksum mismatch for #{engine}")
    check(actual.fetch("submitted") == expected.fetch("checksum"), "Stock request checksum mismatch for #{engine}")
  end
end

schema = "rb_checksum51_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles.each do |engine, suffix|
    db = BoardTransfer::Database.new(connection, "checksum_#{suffix}_")
    %w[forums topics posts attachments users].each do |table|
      db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{base}#{suffix}_#{table}")
      db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    end
    db.query("INSERT INTO {prefix}forums SELECT * FROM #{template}.#{base}#{suffix}_forums WHERE forum_type=1 LIMIT 1")
    forum = db.query("SELECT forum_id FROM {prefix}forums").rows.dig(0, 0)
    text = [
      "   O'Neil & \"quotes\" <tag> &#39; [b]literal[/b]   ",
      "First\r\nSecond\rThird\nDecomposed cafe\u0301, 汉字",
      "Leading\uFEFFmiddle BOM\uFEFF and \u00a0 nonbreaking space",
      "{{photo:501}}\nÉté & photo"
    ]
    Dir.mktmpdir("phpbb-checksum-") do |dir|
      file = File.join(dir, "discussions")
      BoardTransfer.new_file(file) do |io|
        writer = BoardTransfer::Writer.new(io, "rubyboard")
        writer.add("forum", id: 1, name: "Synthetic board")
        writer.add("topic", id: 2, title: "Synthetic topic", pinned: false, locked: false)
        text.each_with_index { |body, i| writer.add("post", id: i+3, name: "Guest", time: 1600000000+i, author: 0, body: body) }
        writer.finish
      end
      target = BoardTransfer::Target.new(db, engine, { 1 => forum })
      target.write(file)
      check(db.query("SELECT COUNT(*) FROM {prefix}posts").rows == [[0]], "Trial wrote more than review")
      target.write(file, apply: target.approval)
      posts = db.query("SELECT post_id, topic_id FROM {prefix}posts ORDER BY post_id").rows
      verify_stock(engine, stock_dirs.fetch(engine), db, posts.map(&:first).zip(text))

      post, topic = posts.last
      name = "O'Neil & café.jpg"
      original = db.query("SELECT post_checksum FROM {prefix}posts WHERE post_id=#{post}").rows.dig(0,0)
      db.snapshot(write: true, commit: false) do
        attachment = db.insert("attachments", post_msg_id: post, topic_id: topic, is_orphan: 0,
          in_message: 0, filetime: 1600000000, physical_filename: "fixture.jpg", real_filename: name,
          extension: "jpg", mimetype: "image/jpeg", filesize: 500, attach_comment: "", thumbnail: 0,
          download_count: 0)
        db.update("posts", "post_id", post, post_attachment: 1)
        issues = []
        BoardMove::PhpbbInlinePhotos.new(db, engine).write(post_id: post, text: text.last,
          placements: [[0, "{{photo:501}}".bytesize, attachment]], issue: ->(*args) { issues << args })
        check(issues.empty?, "Verified photo placement had issue")
        verify_stock(engine, stock_dirs.fetch(engine), db, [[post, text.last.sub("{{photo:501}}", "[attachment=0]#{name}[/attachment]")]])
        check(db.query("SELECT post_checksum FROM {prefix}posts WHERE post_id=#{post}").rows.dig(0,0) != original,
          "Photo rewrite retained stale checksum")
      end
      check(db.query("SELECT post_checksum FROM {prefix}posts WHERE post_id=#{post}").rows.dig(0,0) == original,
        "Rollback left rewritten checksum")

      # The old source digest is deliberately stale. Its native value must
      # have no influence on the projection or subsequent destination digest.
      stale = "f" * 32
      db.update("posts", "post_id", posts.first.first, post_checksum: stale)
      exported = File.join(dir, "native-discussions")
      BoardTransfer::Source.new(db, engine).read(exported, ids: [forum])
      rows = []
      BoardTransfer::Reader.new(exported).each { |row| rows << row }
      check(rows.none? { |row| row.key?("post_checksum") }, "Source checksum leaked into portable records")
      second = File.join(dir, "return-discussions")
      BoardTransfer.new_file(second) do |io|
        writer = BoardTransfer::Writer.new(io, "rubyboard")
        rows.each { |row| writer.add(row.fetch("type"), **row.except("type").transform_keys(&:to_sym)) }
        writer.finish
      end
      db.query("DELETE FROM {prefix}posts")
      db.query("DELETE FROM {prefix}topics")
      return_target = BoardTransfer::Target.new(db, engine, { forum => forum })
      return_target.write(second)
      return_target.write(second, apply: return_target.approval)
      returned = db.query("SELECT post_id, post_checksum FROM {prefix}posts ORDER BY post_id").rows
      verify_stock(engine, stock_dirs.fetch(engine), db, returned.map(&:first).zip(rows.select { |row| row["type"] == "post" }.map { |row| row["body"] }))
      check(returned.first.last != stale, "Stale native source checksum restored")

      edited = text.first + " subsequently edited"
      changed = stock(engine, stock_dirs.fetch(engine),
        [{ "stored" => CGI.escapeHTML(edited), "uid" => "", "submitted" => edited }]).fetch(0).fetch("submitted")
      check(changed == BoardTransfer::PhpbbPostChecksum.calculate(engine, edited) && changed != returned.first.last,
        "Ordinary edited message digest did not change")
    end
    if %w[phpbb30 phpbb31].include?(engine)
      check(BoardTransfer::PhpbbPostChecksum.calculate(engine, "A\uFFFE\uFFFFB").empty?, "Unsupported legacy Unicode checksum asserted")
      check(BoardTransfer::PhpbbPostChecksum.calculate(engine, "A\u1AB0e\u0301B").empty?, "Uncertain legacy combining checksum asserted")
    end
    db.query("ALTER TABLE {prefix}posts DROP COLUMN post_checksum")
    check(BoardTransfer::PhpbbPostChecksum.new(db, engine).fields("text").empty?, "Reduced schema should retain old behavior")
    puts "#{engine}: stock request and edit re-submit digest, returned native posts, attachment rewrite, trial rollback and reduced schema passed"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
