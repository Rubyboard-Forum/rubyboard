#!/usr/bin/env ruby
# Exercise the complete native reader on the stopped forum_move.rb fixture
# with PRESERVE_GROUP_MAIL=yes and PRESERVE_MAIL_FILES=yes. Require the lab
# socket, PREFIX, synthetic MEDIA_ROOT and HISTORY_KEY_FILE used for that move.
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

# Apply a fixture edit in the snapshot that the reader already requests.
# A second nested transaction would implicitly commit the first in MariaDB.
class ChangedMailbox < BoardTransfer::Database
  attr_accessor :edit

  def snapshot
    super(write: true, commit: false) do
      if edit
        raise "Expected exactly one changed row" unless query(edit).affected_rows == 1
      end
      yield
    end
  end
end

engine = ARGV.first
abort "Choose a disposable forum_move fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(engine)
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated local prefix" unless /\A[a-zA-Z0-9_]{1,34}\z/.match?(prefix) && socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = ChangedMailbox.new(connection, prefix)
ENV["PRESERVE_MAIL_FILES"] = ENV["PRESERVE_GROUP_MAIL"] = "yes"

users, id, name, stamp, email, pm, subject, body, deliveries = case engine
when "mybb18"
  %w[users uid username regdate email privatemessages subject message privatemessages]
when "smf20", "smf21"
  %w[members id_member member_name date_registered email_address personal_messages subject body pm_recipients]
else
  %w[users user_id username user_regdate user_email privmsgs message_subject message_text privmsgs_to]
end
db.require_transactional!([users, pm, deliveries].uniq)
accounts = db.query("SELECT #{name},#{id} FROM {prefix}#{users} WHERE #{email} LIKE 'rb-%@example.invalid'").rows
abort "Use synthetic accounts only" unless accounts.map(&:first).sort == %w[Author Host Peer Reader archive_guest]
reader = accounts.to_h.fetch("Reader")
author = accounts.to_h.fetch("Author")
club = "SELECT #{engine.start_with?("smf") ? "id_pm" : "msg_id"} FROM {prefix}#{pm} WHERE #{subject}='Club 1'"
single = "WHERE #{subject}='Single delivery'"
single += " AND uid=#{reader}" if engine == "mybb18"
changed_text = "UPDATE {prefix}#{pm} SET #{body}='Replacement' #{single}"
changed_member = "UPDATE {prefix}#{users} SET #{stamp}=#{stamp}+1 WHERE #{id}=#{reader}"
remove_recipient, remove_sender = case engine
when "mybb18"
  [reader, author].map { |owner| "DELETE FROM {prefix}#{pm} WHERE uid=#{owner} AND subject='Club 1'" }
when "smf20", "smf21"
  ["UPDATE {prefix}pm_recipients SET deleted=1 WHERE id_pm IN (#{club}) AND id_member=#{reader}",
   "UPDATE {prefix}personal_messages SET deleted_by_sender=1 WHERE subject='Club 1'"]
else
  [reader, author].map { |owner| "DELETE FROM {prefix}privmsgs_to WHERE msg_id IN (#{club}) AND user_id=#{owner}" }
end

read = lambda do |edit = nil|
  db.edit = edit
  Dir.mktmpdir("returned-files") do |dir|
    path = File.realpath(dir)
    BoardMove::NativeSource.new(db, engine).read(path)
    package = BoardMove::Package.new(path)
    letters, files, warnings = {}, {}, []
    package.each do |row|
      case row.fetch("type")
      when "mail_item"
        raise "Duplicate envelope" if letters.key?(row["id"])
        letters[row["id"]] = row
      when "mail_file"
        raise "Unverified or duplicate file" if row.fetch("released") || files.key?(row.fetch("name"))
        files[row["name"]] = [row.fetch("mail"), Digest::SHA256.hexdigest(package.bytes(row))]
      when "issue"
        warnings << row.fetch("reason") if row["kind"] == "mail_file"
      end
    end
    raise "File escaped its recovered envelope" unless files.values.all? { |key, _| letters.key?(key) }
    [files.transform_values { |key, digest| [letters.fetch(key), digest] }, warnings]
  end
end
baseline, = read.call
raise "Missing original files" unless baseline.length == 7 && baseline.fetch("Group.bin").first.fetch("subject") == "Private group"
raise "Wrong held private file" unless baseline.fetch("Café.txt").last == Digest::SHA256.hexdigest("Personal")
[remove_recipient, remove_sender].each_with_index do |edit, i|
  files, = read.call(edit)
  raise "Unrelated files changed" unless files.keys.sort == baseline.keys.sort
  expected = [author, *accounts.to_h.values_at("Host", "Reader", "Peer")] - [i.zero? ? reader : author]
  %w[Meeting.txt Held.txt Disguised.txt Policy.pdf].each do |filename|
    letter, digest = files.fetch(filename)
    kept = letter.fetch("recipients").filter_map { |copy| copy["member"] if copy["kept"] }
    kept << letter["sender"] if letter.fetch("sent")
    raise "Lost or revived a copy" unless kept.sort == expected.sort && digest == baseline.fetch(filename).last
  end
end
files, warnings = read.call(changed_text)
raise "File followed replaced mail" if files.key?("Café.txt") || warnings.empty?
raise "Unrelated header lost" unless files.key?("Group.bin") && files.key?("Absent.txt")
files, warnings = read.call(changed_member)
raise "Reused identity inherited files" if (files.keys & %w[Group.bin Café.txt Held.txt]).any? || warnings.empty?
raise "Independent recipient lost mail" unless files.key?("Absent.txt")
raise "Private file edits did not roll back" unless read.call.first == baseline
# Reuse the real native binding but shorten its cutoff. A retained import
# must still see that cutoff. A later letter can reuse a deleted row ID.
db.edit = nil
db.snapshot do
  key = BoardMove::HistoryCipher.load!
  headers = []
  BoardMove::NativeHistoryStore.new(db, engine, key).read do |row|
    headers << row if row["kind"] == BoardMove::ProtectedMailFile::HEAD && row.dig("data", "name") == "Café.txt"
  end
  raise "Expected one private binding" unless headers.one?
  head = headers.first
  binding = JSON.parse(head.dig("data", "binding"))
  ids = binding.fetch("native").fetch("ids")
  letter = baseline.fetch("Café.txt").first
  cutoff = letter.fetch("time") + 1
  raise "Expired fixture expected" unless cutoff < Time.now.to_i
  old = head.merge("origin" => SecureRandom.hex(16), "expires" => cutoff)
  check = lambda do |*entries|
    archive = BoardMove::NativeMailFileArchive::Reader.new(db, engine, issue: ->(*) {})
    entries.each { |entry| archive.register(entry) }
    archive.match(letter, ids: ids)
  end
  raise "Renewed expired letter" unless check.call(old) == cutoff
  raise "Duplicate letters renewed expiry" unless check.call(head, old) == cutoff
  binding.fetch("native")["content"] = "0" * 64
  other = old.merge("data" => old.fetch("data").merge("binding" => JSON.generate(binding)))
  raise "Unrelated expired header blocked reuse" unless check.call(other, head) == head.fetch("expires")
end
connection.close
puts "#{engine}: seven files on hold, independent native copy deletion, replaced text and identities, group isolation, expiry, ID reuse and rollback passed"
