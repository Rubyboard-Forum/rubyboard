#!/usr/bin/env ruby
# On an opted-in forum_move.rb fixture, exercise the full native reader
# against changes rolled back within each read transaction. No file writes
# outside the private temporary transfer directories.
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/inventory"
require_relative "../../lib/board_move/native_preferences"
require_relative "../../lib/board_move/native_access_source"
require_relative "../../lib/board_move/native_media"
require_relative "../../lib/board_move/native_source"

class ImageSnapshot < BoardTransfer::Database
  attr_accessor :change

  def snapshot
    super(write: true, commit: false) do
      raise "Expected exactly one changed row" if change && query(change).affected_rows != 1
      yield
    end
  end
end

engine = ARGV.first
abort "Choose a disposable test fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(engine)
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated local prefix" unless /\A[a-zA-Z0-9_]{1,34}\z/.match?(prefix) && socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = ImageSnapshot.new(connection, prefix)
users, id, name, stamp, email, attachment = case engine
when "mybb18" then %w[users uid username regdate email aid]
when "smf20", "smf21" then %w[members id_member member_name date_registered email_address id_attach]
else %w[users user_id username user_regdate user_email attach_id]
end
db.require_transactional!([users, "attachments", "rubyboard_history"])
accounts = db.query("SELECT #{name},#{id} FROM {prefix}#{users} WHERE #{email} LIKE 'rb-%@example.invalid'").rows
abort "Use the synthetic forum_move.rb fixture" unless accounts.map(&:first).sort == %w[Author Host Peer Reader archive_guest]
author = accounts.to_h.fetch("Author")
read = lambda do |preserve, sql = nil|
  ENV["PRESERVE_IMAGE_ORIGINALS"] = preserve
  db.change = sql
  Dir.mktmpdir("returned-photos") do |dir|
    path = File.realpath(dir)
    BoardMove::NativeSource.new(db, engine).read(path)
    package = BoardMove::Package.new(path)
    files, warnings = {}, []
    package.each do |row|
      if %w[image avatar].include?(row["type"])
        key = row["type"] == "image" ? row.fetch("alt") : row.fetch("member")
        raise "Unexpected duplicate media" if files.key?(key)
        key = key.delete_suffix(".jpg") if key.is_a?(String)
        files[key] = [row["id"], package.bytes(row)]
      elsif row["type"] == "issue" && row["kind"] == "image_original"
        warnings << row.fetch("id")
      end
    end
    [files, warnings]
  end
end

rendered, defaults = read.call(nil)
originals, warnings = read.call("yes")
raise "Expected opt-in only" unless defaults.size == 4 && warnings.empty? && originals.size == 4
raise "Expected metadata in two sources" unless originals.values.count { |_, bytes| bytes.include?("PRIVATE-IMAGE-FIXTURE") } == 2
raise "Source metadata escaped" if rendered.values.any? { |_, bytes| bytes.include?("PRIVATE-IMAGE-FIXTURE") }
raise "Expected processed JPEGs" unless originals.keys.all? { |key| originals[key] != rendered.fetch(key) }

photo = originals.fetch("Native caption").first
changed = "UPDATE {prefix}#{users} SET #{stamp}=#{stamp}+1 WHERE #{id}=#{author}"
files, notices = read.call("yes", changed)
raise "Missing identity notices" unless notices.sort == [photo, author].sort
["Native caption", author].each { |key| raise "Original returned to a reused account" unless files[key] == rendered[key] }
raise "Unrelated originals changed" unless files.except(author, "Native caption") == originals.except(author, "Native caption")

caption_field = engine.start_with?("phpbb") ? "attach_comment" : "filename"
files, notices = read.call("yes", "UPDATE {prefix}attachments SET #{caption_field}='Later title.jpg' WHERE #{attachment}=#{Integer(photo)}")
raise "Lost the newer caption" unless files.fetch("Later title") == originals.fetch("Native caption") && notices.empty?
files, notices = read.call("yes", "DELETE FROM {prefix}attachments WHERE #{attachment}=#{Integer(photo)}")
raise "Deleted photo returned" unless notices == [photo] && files == originals.except("Native caption")
raise "Fixture edits persisted" unless read.call("yes") == [originals, []]

# Simulate a changed file payload without altering any native path or row.
db.snapshot do
  issues = []
  index = BoardMove::NativeImageArchive::Reader.new(db, engine, issue: ->(*args) { issues << args })
  history = BoardMove::NativeHistoryStore.new(db, engine, BoardMove::HistoryCipher.load!)
  history.read do |row|
    index.register(row, history.count) if row["kind"] == BoardMove::ProtectedImage::HEAD
  end
  replacement = rendered.fetch("Native caption").last
  attrs = { member: author }
  bytes = index.recover(history, "avatar", replacement, attrs)
  raise "Changed bytes revived an earlier original" unless bytes == replacement && issues.size == 1
end
connection.close
puts "#{engine}: metadata withheld by default, four originals returned, owner reuse, deleted photo, changed JPEG, edited caption and rollback passed"
