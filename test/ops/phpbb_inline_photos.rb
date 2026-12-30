#!/usr/bin/env ruby
require "cgi"
require "json"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_inline_photos"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB inline-photo prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,32}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

def check(condition, message)
  raise message unless condition
end

def stock(engine, **row)
  result, errors, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "error_reporting=8191",
    File.join(__dir__, "phpbb_inline_photos_renderer.php"), ENV.fetch("PHPBB_ROOT"), engine, stdin_data: JSON.generate(row))
  check(status.success?, "Stock phpBB attachment formatter failed: #{errors}\n#{result}")
  JSON.parse(result)
end

def stock_rows(db, engine, post)
  order = engine == "phpbb30" ? "filetime DESC, post_msg_id ASC" : "attach_id DESC, post_msg_id ASC"
  columns = %w[attach_id extension physical_filename real_filename filesize attach_comment thumbnail download_count]
  db.query("SELECT #{columns.join(',')} FROM {prefix}attachments WHERE post_msg_id=#{post} AND in_message=0 ORDER BY #{order}").rows.map do |row|
    columns.zip(row).to_h
  end
end

def stored_post(db, post)
  db.query("SELECT post_text,bbcode_uid,bbcode_bitfield,enable_bbcode,enable_smilies,enable_magic_url FROM {prefix}posts WHERE post_id=#{post}").rows.first
end

def normalized(raw, uid)
  text = raw.gsub(/<br\s*\/?>\n?/i, "\n").gsub(/<[^<>]*>/, "")
  text = text.gsub(":#{uid}]", "]") unless uid.empty?
  CGI.unescapeHTML(text)
end

def attach(db, post, time, name:, topic: 4, orphan: 0, in_message: 0, extension: "jpg")
  db.insert("attachments", post_msg_id: post, topic_id: topic, is_orphan: orphan, in_message: in_message, filetime: time,
    physical_filename: "fixture_#{post}_#{time}_#{name.hash.abs}", real_filename: name, extension: extension,
    mimetype: extension == "jpg" ? "image/jpeg" : "text/plain", filesize: 500, attach_comment: "", thumbnail: 0, download_count: 0)
end

def marker(index, name) = "[attachment=#{index}]#{name}[/attachment]"

def initial_body(text, modern)
  escaped = CGI.escapeHTML(text)
  modern ? "<t>#{escaped.gsub("\n", "<br/>\n")}</t>" : escaped
end

begin
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Inline photo fixture prefix already exists")
  db.query(<<~SQL)
    CREATE TABLE {prefix}posts (
      post_id MEDIUMINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, topic_id MEDIUMINT UNSIGNED NOT NULL,
      post_text MEDIUMTEXT NOT NULL, post_attachment TINYINT UNSIGNED DEFAULT 1,
      bbcode_uid VARCHAR(8) NOT NULL DEFAULT '', bbcode_bitfield VARCHAR(255) NOT NULL DEFAULT '',
      enable_bbcode TINYINT UNSIGNED DEFAULT 0, enable_smilies TINYINT UNSIGNED DEFAULT 0, enable_magic_url TINYINT UNSIGNED DEFAULT 0
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}attachments (
      attach_id MEDIUMINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, post_msg_id MEDIUMINT UNSIGNED NOT NULL, topic_id MEDIUMINT UNSIGNED NOT NULL,
      in_message TINYINT UNSIGNED DEFAULT 0, is_orphan TINYINT UNSIGNED DEFAULT 0, filetime INT UNSIGNED NOT NULL,
      physical_filename VARCHAR(255) NOT NULL, real_filename VARCHAR(255) NOT NULL, extension VARCHAR(100) NOT NULL,
      mimetype VARCHAR(100) NOT NULL, filesize INT UNSIGNED NOT NULL, attach_comment TEXT NOT NULL,
      thumbnail TINYINT UNSIGNED DEFAULT 0, download_count MEDIUMINT UNSIGNED DEFAULT 0,
      KEY (filetime), KEY (post_msg_id)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3
  SQL
  db = BoardTransfer::Database.new(connection, prefix)
  adapter = BoardMove::PhpbbInlinePhotos.new(db, engine)
  modern = %w[phpbb32 phpbb33].include?(engine)
  uid, bitfield = modern ? ["", ""] : ["1234abcd", "AAg="]
  issues = []
  issue = ->(*args) { issues << args }

  post = db.insert("posts", topic_id: 4, post_text: "")
  a = attach(db, post, 200, name: "Photo A & café.jpg")
  doc = attach(db, post, 300, name: "Document.txt", extension: "txt")
  b = attach(db, post, 100, name: "Photo B.jpg")
  orphan = attach(db, post, 150, name: "Orphan.jpg", orphan: 1)
  pm = attach(db, post, 400, name: "Message photo.jpg", in_message: 1)
  foreign_post = db.insert("posts", topic_id: 5, post_text: "")
  other = attach(db, foreign_post, 500, name: "Other post.jpg", topic: 5)
  slots = stock_rows(db, engine, post)
  check(slots.map { |row| row["attach_id"] } == (engine == "phpbb30" ? [doc, a, orphan, b] : [orphan, b, doc, a]), "Unexpected stock slot order")
  positions = slots.map { |row| row["attach_id"] }.each_with_index.to_h
  a_token = marker(positions.fetch(a), "Photo A & café.jpg")
  b_token = marker(positions.fetch(b), "Photo B.jpg")
  source = stock(engine, operation: "parse", body: [a_token, b_token, marker(positions.fetch(doc), "Document.txt"),
    marker(positions.fetch(orphan), "Orphan.jpg")].join("\n"), uid: uid).fetch("body")
  # A literal token with identical visible text precedes an actual parsed
  # attachment. The offset must name the latter, not a string-search match.
  prefix_text = "Café & cinema\n#{a_token}\n"
  source = modern ? source.sub(/\A<r>/, "<r>#{CGI.escapeHTML(prefix_text)}") : CGI.escapeHTML(prefix_text) + source
  db.update("posts", "post_id", post, post_text: source, bbcode_uid: uid, bbcode_bitfield: bitfield)
  text = normalized(source, uid)
  placements = adapter.read(post_id: post, text: text, images: [a, b, other, orphan, pm], issue: issue)
  expected = [[text.b.rindex(a_token.b), a_token.bytesize, a], [text.b.index(b_token.b), b_token.bytesize, b]]
  check(placements == expected, "Source parser token did not bind the exact normalized offset and image: #{placements.inspect}")
  check(issues.size == 1 && issues.first.first(2) == ["inline_photo", post], "Skipped document/orphan slot not reported")
  [0, 1].each do |display|
    rendered = stock(engine, operation: "render", body: source, uid: uid, bitfield: bitfield, attachments: slots, display_order: display)
    check(rendered.fetch("rendered").scan(/file\.php\?id=#{a}(?=\D|$)/).size == 1, "Literal or incorrect photo rendered")
    check(rendered.fetch("rendered").include?("file.php?id=#{b}"), "Stock source formatter lost image B")
    check(rendered.fetch("rendered").include?(CGI.escapeHTML(a_token)), "Unparsed literal token changed")
  end

  issues.clear
  check(adapter.read(post_id: post, text: text + "changed", images: [a, b], issue: issue).empty? && issues.any?, "Changed normalized body accepted")
  db.update("attachments", "attach_id", b, topic_id: 99)
  check(adapter.read(post_id: post, text: text, images: [a, b], issue: issue).map(&:last) == [a], "Mismatched attachment topic accepted")
  db.update("attachments", "attach_id", b, topic_id: 4)
  db.update("posts", "post_id", post, post_attachment: 0)
  check(adapter.read(post_id: post, text: text, images: [a, b], issue: issue).empty?, "Unlinked post attachment flag accepted")
  db.update("posts", "post_id", post, post_attachment: 1)
  if engine == "phpbb30"
    db.update("attachments", "attach_id", doc, filetime: 200)
    check(adapter.read(post_id: post, text: text, images: [a, b], issue: issue).map(&:last) == [b], "Ambiguous same-second phpBB 3.0 slot accepted")
    db.update("attachments", "attach_id", doc, filetime: 300)
  end
  if modern
    malformed = source.sub(/index="#{positions.fetch(a)}"/, 'index="999"')
    db.update("posts", "post_id", post, post_text: malformed)
    check(adapter.read(post_id: post, text: normalized(malformed, uid), images: [a, b], issue: issue).map(&:last) == [b], "Mismatched XML attribute and delimiter accepted")
    db.update("posts", "post_id", post, post_text: "<t>#{CGI.escapeHTML(a_token)}</t>")
  else
    db.update("posts", "post_id", post, bbcode_bitfield: "")
    check(adapter.read(post_id: post, text: text, images: [a, b], issue: issue).empty?, "Unparsed legacy attachment accepted")
    db.update("posts", "post_id", post, post_text: CGI.escapeHTML(a_token), bbcode_bitfield: bitfield)
  end
  check(adapter.read(post_id: post, text: a_token, images: [a, b], issue: issue).empty?, "Arbitrary literal source marker accepted")

  original = "Before café\n{{photo:900}}\n[b]literal bold[/b]\n[attachment=0]Literal filename.jpg[/attachment]\n<literal> &amp; text\n{{photo:901}}\nAfter"
  destination = db.insert("posts", topic_id: 8, post_text: initial_body(original, modern))
  first = attach(db, destination, 700, name: "New photo A.jpg", topic: 8)
  middle = attach(db, destination, 800, name: "Ordinary document.txt", topic: 8, extension: "txt")
  second = attach(db, destination, 900, name: "New photo B.jpg", topic: 8)
  target_slots = stock_rows(db, engine, destination)
  target = [[original.b.index("{{photo:900}}"), "{{photo:900}}".bytesize, first], [original.b.index("{{photo:901}}"), "{{photo:901}}".bytesize, second]]
  before = stored_post(db, destination)
  issues.clear
  db.snapshot(write: true, commit: false) do
    adapter.write(post_id: destination, text: original, placements: target, issue: issue)
    check(issues.empty?, "Supported destination placements reported omitted")
    body, written_uid, written_bits, *flags = stored_post(db, destination)
    check(flags == [0, 0, 0], "Inline write enabled ordinary markup or smileys")
    check(modern ? body.start_with?("<r>") : written_uid.match?(/\A[0-9a-f]{8}\z/) && written_bits == "AAg=", "Incorrect native formatter format")
    [0, 1].each do |display|
      rendered = stock(engine, operation: "render", body: body, uid: written_uid, bitfield: written_bits, attachments: target_slots, display_order: display)
      html = rendered.fetch("rendered")
      check(html.scan(/file\.php\?id=(\d+)/).flatten.map(&:to_i) == [first, second], "Native renderer did not use correct photo in each position")
      check(rendered.fetch("remaining").size == 1 && rendered.fetch("remaining").first.include?("file.php?id=#{middle}"), "The ordinary document did not remain in native attachment gallery")
      check(html.include?("[b]literal bold[/b]") && html.include?("[attachment=0]Literal filename.jpg[/attachment]") && html.include?("&lt;literal&gt;"), "Unrelated RubyBoard writing activated or changed")
    end
    transferred = normalized(body, written_uid)
    check(adapter.read(post_id: destination, text: transferred, images: [first, second], issue: issue).map(&:last) == [first, second], "Native destination photos could not be read back")
  end
  check(stored_post(db, destination) == before, "Rehearsal left modified destination post")

  issues.clear
  db.snapshot(write: true, commit: false) do
    adapter.write(post_id: destination, text: original, placements: [target.first.take(2) + [other], target.last], issue: issue)
    body, written_uid, written_bits = stored_post(db, destination)
    check(body.include?("{{photo:900}}") && issues.size == 1, "Foreign attachment placement did not remain inert")
    rendered = stock(engine, operation: "render", body: body, uid: written_uid, bitfield: written_bits, attachments: target_slots, display_order: 0)
    check(rendered.fetch("rendered").scan(/file\.php\?id=(\d+)/).flatten.map(&:to_i) == [second], "Foreign photo was bound")
  end
  if engine == "phpbb30"
    db.update("attachments", "attach_id", second, filetime: 700)
    issues.clear
    db.snapshot(write: true, commit: false) do
      adapter.write(post_id: destination, text: original, placements: target, issue: issue)
      check(stored_post(db, destination) == before && issues.any?, "Ambiguous write unexpectedly changed destination")
    end
  end
  puts "#{engine}: native formatter tokens, exact multibyte offsets, complete attachment ordering, stock inline placement in both display orders, inert text, unmatched/foreign/orphan handling and rollback passed"
ensure
  connection.close
end
