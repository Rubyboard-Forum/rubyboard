#!/usr/bin/env ruby
# Commits JPEG and avatar fixtures to one existing member and post on an
# offline disposable native forum. Run outside Rails as forum-bridge runs.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_media"

abort "Set DISPOSABLE_TEST=yes for a test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Unknown native profile" unless BoardMove::ENGINES.include?(engine)
root = Pathname.new(ENV.fetch("MEDIA_ROOT"))
member, post, topic, forum = %w[TEST_MEMBER TEST_POST TEST_TOPIC TEST_FORUM].map { |key| Integer(ENV.fetch(key), 10) }
abort "Expected positive fixture IDs" unless [member, post, topic, forum].all?(&:positive?)
socket = ENV.fetch("DB_SOCKET")
abort "Use an absolute local socket path" unless socket.start_with?("/") && File.socket?(socket)
password = File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: password, encoding: "utf8mb4")
prefix = ENV.fetch("PREFIX", engine.start_with?("phpbb") ? "phpbb_" : engine.start_with?("smf") ? "smf_" : "mybb_")
db = BoardTransfer::Database.new(connection, prefix)
image = BoardImage.process!(StringIO.new(File.binread(File.expand_path("../../public/icon.png", __dir__))))
media_rows = [
  [{"type" => "image", "id" => 9001, "post" => post, "alt" => "Native caption"}, {member_id: member, post_id: post, topic_id: topic, forum_id: forum}],
  [{"type" => "avatar", "member" => member}, {member_id: member, post_id: nil, topic_id: nil, forum_id: nil}]
]

before_paths = root.glob("**/*", File::FNM_DOTMATCH).sort
media = BoardMove::NativeMedia.new(db, engine, root: root.to_s)
db.snapshot(write: true, commit: false) do
  media_rows.each { |row, ids| media.add(row, image, **ids) }
end
media.rollback
raise "Rehearsal left media files" unless root.glob("**/*", File::FNM_DOTMATCH).sort == before_paths

media = BoardMove::NativeMedia.new(db, engine, root: root.to_s)
begin
  db.snapshot(write: true, commit: true) do
    media_rows.each { |row, ids| media.add(row, image, **ids) }
  end
rescue StandardError
  media.rollback
  raise
end
rows = []
media.read { |kind, bytes, attrs| rows << [kind, bytes, attrs] }
found_image = rows.find { |kind, _, attrs| kind == "image" && attrs[:post] == post }
found_avatar = rows.find { |kind, _, attrs| kind == "avatar" && attrs[:member] == member }
raise "Native media roundtrip failed: #{rows.filter_map { |kind, _, attrs| attrs if kind == 'issue' }}" unless found_image && found_avatar
raise "Wrong image caption" unless found_image.last[:alt].start_with?("Native caption")
raise "Avatar dimensions changed" unless BoardImage.jpeg_size(found_avatar[1]) == [128, 128]
raise "Image dimensions changed" unless BoardImage.jpeg_size(found_image[1]) == BoardImage.jpeg_size(image)
connection.close
puts "#{engine} passed native image/avatar write, rehearsal cleanup and re-extraction"
