#!/usr/bin/env ruby
# Run after test/ops/forum_move.rb with CHECK_MAIL_FOLDERS=yes and
# CHECK_HISTORY=yes on a synthetic fixture. No permanent native writes.
# Export DB_SOCKET, DB_NAME, DB_USER, PREFIX and HISTORY_KEY_FILE.
#   DISPOSABLE_TEST=yes ruby test/ops/mail_folder_recovery.rb smf21
require "set"
require "json"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"
require_relative "../../lib/board_move/native_mail_folders"

abort "Choose a disposable forum_move fixture" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated prefix and a local socket" unless /\A[A-Za-z0-9_]{1,34}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
key = BoardMove::HistoryCipher.load!(ENV.fetch("HISTORY_KEY_FILE"))

class FolderRows
  attr_reader :result

  def initialize
    @result = []
  end

  def add(kind, member:, name:)
    raise "Unexpected record type" unless kind == "mail_folder"
    @result << [member, name]
  end
end

account, pk, stamp, folders = case engine
when "mybb18" then %w[users uid regdate users]
when "smf20" then %w[members id_member date_registered members]
when "smf21" then %w[members id_member date_registered pm_labels]
else %w[users user_id user_regdate privmsgs_folder]
end
db.require_transactional!([account, folders].uniq)
saved = []
db.snapshot do
  BoardMove::NativeHistoryStore.new(db, engine, key).read do |row|
    saved << row if row.fetch("kind") == "mail_folder"
  end
end
raise "Expected one protected folder" unless saved.one?
owner = saved.first.fetch("member")
native = "Café & prints"
long = "Long folder " + "x" * 80
base = [[owner, native], [owner, long]]
warning = [["mail_folder", owner, BoardMove::NativeMailFolders::CHANGED]]

read = lambda do |members = Set[owner]|
  rows, issues = FolderRows.new, []
  BoardMove::NativeMailFolders.new(db, engine, issue: ->(*args) { issues << args }).export(
    rows, members: members, saved: saved)
  [rows.result.sort, issues]
end
check = lambda do |expected|
  raise "Unexpected private folder state or warning" unless read.call == expected
end
check.call([base, []])
raise "Excluded owner restored" unless read.call(Set.new) == [[], warning]
db.snapshot(write: true) do
  db.query("UPDATE {prefix}#{account} SET #{stamp}=#{stamp}+1 WHERE #{pk}=#{owner}")
  check.call([[[owner, native]], warning])
end
check.call([base, []])

# The fixture has one native custom definition for Reader. No delivery
# rows use it. A native rename or deletion must win on the next read.
[false, true].each do |rename|
  db.snapshot(write: true) do
    case engine
    when "mybb18"
      raw = db.query("SELECT pmfolders FROM {prefix}users WHERE uid=#{owner}").rows.fetch(0).first
      parts = raw.split('$%%$')
      raise "Expected exactly one custom MyBB folder" unless parts.size == 6
      id = parts.pop.split("**").first
      parts << "#{id}**Changed" if rename
      db.update("users", "uid", owner, pmfolders: parts.join('$%%$'))
    when "smf20"
      db.update("members", "id_member", owner, message_labels: rename ? "Changed" : "")
    else
      key_field, name_field = engine == "smf21" ? %w[id_member name] : %w[user_id folder_name]
      action = rename ? "UPDATE {prefix}#{folders} SET #{name_field}='Changed'" : "DELETE FROM {prefix}#{folders}"
      raise "Expected one custom folder" unless db.query("#{action} WHERE #{key_field}=#{owner}").affected_rows == 1
    end
    check.call([rename ? [[owner, "Changed"]] : [], warning])
  end
  check.call([base, []])
end
connection.close
puts "#{engine}: empty folders, encrypted fallback, account and list changes, exclusions and rollback passed"
