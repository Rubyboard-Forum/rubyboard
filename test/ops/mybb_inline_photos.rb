#!/usr/bin/env ruby
# Use a freshly installed stock MyBB 1.8 clone with one synthetic SmokeAdmin.
# Export DB_SOCKET, DB_NAME, DB_USER, PREFIX and MYBB_ROOT for this clone.
# PHP_BIN and DB_PASSWORD_FILE are optional. No web listener is needed.
#   DISPOSABLE_TEST=yes ruby test/ops/mybb_inline_photos.rb mybb18
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_media"
require_relative "../../lib/board_move/mybb_inline_photos"

abort "Choose a disposable MyBB clone" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix = ENV.fetch("PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use a dedicated prefix and local socket" unless /\A[A-Za-z0-9_]{1,28}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
app = Pathname.new(ENV.fetch("MYBB_ROOT")).realpath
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

abort "Use an empty installation" unless db.query("SELECT username FROM {prefix}users").rows == [[admin]] &&
  %w[posts threads attachments].all? { |table| db.query("SELECT 1 FROM {prefix}#{table} LIMIT 1").rows.empty? }
page(admin, "index.php")
%w[forums threads posts attachments settings].each { |table| db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB") }
db.query("ALTER TABLE {prefix}attachments AUTO_INCREMENT=87")
user = db.query("SELECT uid FROM {prefix}users").rows.first.fetch(0)
forum = db.query("SELECT fid FROM {prefix}forums WHERE type='f' AND active=1 ORDER BY fid LIMIT 1").rows.first.fetch(0)
db.update("forums", "fid", forum, allowhtml: 0, allowmycode: 0)
stamp = Time.now.to_i - 3600
base = { uid: user, username: admin, fid: forum, subject: "Photo test", dateline: stamp, visible: 1 }
topic = db.insert("threads", **base, notes: "", lastposter: admin, lastposteruid: user, lastpost: stamp)
post = db.insert("posts", **base, tid: topic, message: "Initial", smilieoff: 1)
other = db.insert("posts", **base, tid: topic, message: "Other", dateline: stamp + 1, smilieoff: 1)
db.update("threads", "tid", topic, firstpost: post)

media = BoardMove::NativeMedia.new(db, "mybb18", root: app.to_s)
bytes = File.binread(File.expand_path("../fixtures/files/landscape.png", __dir__))
[post, other, post, post].each_with_index do |pid, index|
  media.add({ "type" => "image", "id" => index + 10, "alt" => "frame#{index}" }, bytes,
    post_id: pid, topic_id: topic, member_id: user, forum_id: forum)
end
first, foreign, last, hidden = db.query("SELECT aid FROM {prefix}attachments ORDER BY aid").rows.flatten
db.update("attachments", "aid", hidden, visible: 0)
images = [first, foreign, last, hidden]
adapter = BoardMove::MybbInlinePhotos.new(db, "mybb18")
issues = []
issue = lambda do |kind, id, reason|
  raise "Unsafe issue" unless kind == "inline_photo" && id == post && !reason.match?(/\d|frame|secret/)
  issues << reason
end
message = -> { db.query("SELECT message FROM {prefix}posts WHERE pid=#{post}").rows.first.first }
thumbnail = ->(id) { db.query("SELECT thumbnail FROM {prefix}attachments WHERE aid=#{id}").rows.first.first }
native = "é🌳\r\n[AttAchMent=#{last}]\n[attachment=#{first}]\n[attachment=#{last}]"
unresolved = "\n[attachment=0#{first}]\n[attachment=#{foreign}]\n[attachment=#{hidden}]\n[attachment=9999]"
db.update("posts", "pid", post, message: native + unresolved)
page(admin, "rebuild")
html = page(admin, "showthread.php", "tid=#{topic}")
raise "Stock MyBB did not parse IDs" unless html.scan(%r{href="attachment.php\?aid=#{last}"}).size == 2 &&
  unresolved.lines.map(&:strip).all? { |token| html.include?(token) }
actual = adapter.read(post_id: post, text: message.call, images: images, issue: issue)
expected = native.b.enum_for(:scan, /\[attachment=(\d+)\]/i).map do
  match = Regexp.last_match
  [match.begin(0), match[0].bytesize, match[1].to_i]
end
raise "Wrong UTF-8 byte placements" unless actual == expected && issues.size == 1
raise "Image eligibility ignored" unless adapter.read(post_id: post, text: message.call, images: [last], issue: issue) ==
  [expected.first, expected.last]
raise "Mismatched source accepted" unless adapter.read(post_id: post, text: native, images: images, issue: issue).empty?

text = "secret é🌳 [AttacHment=#{first}] [attac\rhment=#{last}] <&>\r\n" \
  "Here\n{{photo:20}}\nBetween\n{{photo:21}}\nAgain\n{{photo:20}}\nAfter"
db.update("posts", "pid", post, message: text)
placements = text.b.enum_for(:scan, /\{\{photo:(\d+)\}\}/).map do
  match = Regexp.last_match
  [match.begin(0), match[0].bytesize, match[1] == "20" ? last : first]
end
write = lambda do |positions, writer = adapter|
  issues.clear
  writer.write(post_id: post, text: text, placements: positions, issue: issue)
end
db.snapshot(write: true) do
  write.call([])
  raise "Literal-only body activated" unless message.call.include?("&#91;AttacHment=") && message.call.include?("{{photo:20}}")
end
db.snapshot(write: true) do
  db.update("attachments", "aid", first, filetype: "application/octet-stream")
  invalid = placements.zip([foreign, hidden, first]).map { |(offset, length, _), id| [offset, length, id] }
  write.call(invalid)
  raise "Wrong attachment bound" unless issues.size == 2 && message.call.scan("{{photo:").size == 3
end
db.snapshot(write: true) do
  db.query("UPDATE {prefix}settings SET value='0' WHERE name='enableattachments'")
  disabled = BoardMove::MybbInlinePhotos.new(db, "mybb18")
  write.call(placements, disabled)
  raise "Disabled attachment expanded" unless issues.size == 2 && message.call.scan("{{photo:").size == 3
  db.update("posts", "pid", post, message: native)
  raise "Disabled attachment read" unless disabled.read(post_id: post, text: native, images: images, issue: issue).empty?
end
db.snapshot(write: true) do
  db.query("UPDATE {prefix}settings SET value='download' WHERE name='attachthumbnails'")
  write.call(placements, BoardMove::MybbInlinePhotos.new(db, "mybb18"))
  raise "Download-only policy changed" unless issues.size == 2 && thumbnail.call(last) == "" &&
    message.call.include?("[attachment=#{last}]")
end
db.snapshot(write: true) do
  marker = "{{photo:1}}"
  full = (marker + "\n").ljust(65_535, "x")
  db.update("posts", "pid", post, message: full)
  issues.clear
  adapter.write(post_id: post, text: full, placements: [[0, marker.bytesize, first]], issue: issue)
  raise "Full post was truncated" unless message.call == full && issues.size == 1 && thumbnail.call(first) == ""
  begin
    write.call(placements)
    raise "Overwrote a changed destination"
  rescue BoardMove::Invalid
    raise "Unexpected changed destination" unless message.call == full
  end
end
db.snapshot(write: true) do
  write.call(placements)
  raise "Missing thumbnail flag" unless thumbnail.call(last) == "SMALL"
end
raise "Rehearsal wrote data" unless message.call == text && thumbnail.call(last) == ""
db.snapshot(write: true, commit: true) { write.call(placements) }
written = message.call
expected = text.gsub("[", "&#91;").gsub("{{photo:20}}", "[attachment=#{last}]").gsub("{{photo:21}}", "[attachment=#{first}]")
raise "Changed text outside markers" unless written == expected && issues.size == 1
raise "Unrelated photo affected" unless thumbnail.call(foreign) == "" && thumbnail.call(hidden) == ""
issues.clear
ids = adapter.read(post_id: post, text: written, images: [first, last], issue: issue).map(&:last)
raise "Readback mismatch" unless ids == [last, first, last] && issues.empty?
page(admin, "rebuild")
html = page(admin, "showthread.php", "tid=#{topic}")
section = html[/Here(.*?)After/m, 1]
src = %r{<img src="attachment.php\?aid=(\d+)"}
raise "Stock renderer lost inline images" unless section && section.scan(src).flatten.map(&:to_i) == ids &&
  html.scan(src).size == 3 && html.include?("&#91;AttacHment=#{first}]") && html.include?("&#91;attachment=#{last}]")
download = page(admin, "attachment.php", "aid=#{last}")
raise "Inline image unavailable" unless download.start_with?(BoardImage::JPEG_HEADER) && download.end_with?(BoardImage::JPEG_END)
puts "MyBB inline photo checks passed, including stock rendering and download"
