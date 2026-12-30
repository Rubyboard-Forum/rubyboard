#!/usr/bin/env ruby
# Use the synthetic test/ops/forum_move.rb accounts on a socket-only lab.
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX for the chosen profile.
#   DISPOSABLE_TEST=yes ruby test/ops/group_mail_recovery.rb smf21
# No real history key is needed. The only native changes roll back.
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/history_cipher"
require_relative "../../lib/board_move/native_group_mail"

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

class GroupMailRows
  attr_reader :letters

  def initialize
    @letters = []
  end

  def add(kind, **fields)
    raise "Unexpected return record" unless kind == "mail_item" && fields.keys.all?(String) && !fields.key?("type")
    @letters << BoardMove::GroupMailRecord.validate!(fields.merge("type" => kind))
  end
end

class GroupMailHistory
  attr_reader :records

  def initialize(engine)
    @engine, @records = engine, []
    @cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
  end

  def prepared? = true

  def save_group_mail(mail, signature:)
    row = BoardMove::NativeGroupMail.record(mail, engine: @engine, origin: SecureRandom.hex(16), signature: signature)
    context = ["test", @engine, @records.length]
    restored = @cipher.open(@cipher.seal(row, context), context)
    raise "Encrypted group mail changed" unless restored == row
    @records << BoardMove::HistoryRecord.validate!(restored)
  end
end

def invalid!(reason)
  yield
  raise reason
rescue BoardMove::Invalid
  nil
end

table, pk, name, registered, contact = case engine
when "mybb18" then %w[users uid username regdate email]
when "smf20", "smf21" then %w[members id_member member_name date_registered email_address]
else %w[users user_id username user_regdate user_email]
end
db.require_transactional!([table])
accounts = lambda do
  db.query(<<~SQL).rows
    SELECT #{name},#{pk},#{registered} FROM {prefix}#{table}
    WHERE #{contact} LIKE 'rb-%@example.invalid' ORDER BY #{pk}
  SQL
end
original = accounts.call
abort "Use only the synthetic member fixture" unless original.map(&:first).sort == %w[Author Host Peer Reader archive_guest]
ids = original.to_h { |handle, id, _| [handle, id] }
author, reader, peer, host = ids.values_at("Author", "Reader", "Peer", "Host")
members = Set[author, reader, peer, host]
stamp = Time.now.to_i - 60
mail = {
  "type" => "mail_item", "id" => 12, "sender" => author, "sent" => true, "time" => stamp,
  "body" => "Private body", "subject" => "Private heading", "sent_labels" => ["Private label"],
  "groups" => [{ "id" => 8, "blind" => true }, { "name" => "Past club", "blind" => false, "retired" => true }],
  "recipients" => [
    { "member" => reader, "kept" => true, "read" => true, "via_group" => true, "blind" => true, "labels" => ["Filed"] },
    { "member" => peer, "kept" => false, "read" => false, "blind" => true },
    { "member" => host, "kept" => true, "read" => false, "blind" => false }
  ]
}
history = GroupMailHistory.new(engine)
issues = []
report = lambda do |kind, id, reason|
  raise "Unexpected warning or private details" unless kind == "mail_item" && id == 12 &&
    reason.is_a?(String) && !reason.empty? && !reason.match?(/Private (body|heading|label)|Film Club|Past club|Filed/)
  issues << reason
end
adapter = BoardMove::NativeGroupMail.new(db, engine, issue: report, preserve: "yes")
off = BoardMove::NativeGroupMail.new(db, engine, issue: report, preserve: "no")
names = { 8 => "Film Club" }
options = { history: history, names: names, expires: stamp + 3600, files: false }
invalid!("Out-of-policy deadline accepted") { adapter.save(mail, **options.merge(expires: stamp + 181 * 86_400)) }
[
  [off, mail, {}],
  [adapter, mail, { files: true }],
  [adapter, mail, { names: {} }],
  [adapter, mail, { names: { 8 => "Unsafe\nname" } }],
  [adapter, mail.merge("time" => stamp - 3600), { expires: stamp }],
  [adapter, mail.merge("imported_until" => stamp + 60), {}],
  [adapter, mail.merge("body" => "\u0001" * 100_000), {}]
].each do |writer, letter, overrides|
  issues.clear
  result = writer.save(letter, **options.merge(overrides))
  raise "Unsupported letter was not explicitly omitted" unless result == false && issues.one? && history.records.empty?
end

sender_only = mail.merge("recipients" => [])
expected = [mail, sender_only].each_with_index.map do |letter, index|
  issues.clear
  raise "Missing retained group letter" unless adapter.save(letter, **options) && issues == [BoardMove::NativeGroupMail::RETAINED]
  letter.merge("id" => 13 + index, "imported_until" => stamp + 3600,
    "groups" => [{ "name" => "Film Club", "blind" => true, "retired" => true }, letter["groups"].last])
end
mixed, single = history.records
raise "Expected exactly two separate protected records" unless history.records.size == 2
read = lambda do |saved: [mixed, single], include_ids: members, reader_adapter: adapter, after: 12|
  rows = GroupMailRows.new
  issues.clear
  reader_adapter.export(rows, saved: saved, members: include_ids, after: after)
  [rows.letters, issues.dup]
end
raise "Mailbox collision, header or copy changed" unless read.call == [expected, []]
omitted, warnings = read.call(reader_adapter: off)
raise "Disabled read recovered group mail" unless omitted.empty? && warnings.size == 2
invalid!("Repeated protected letter accepted") { read.call(saved: [mixed, mixed]) }
invalid!("Exhausted mailbox IDs wrapped") { read.call(after: 2**63 - 1) }
invalid!("Changed expiration accepted") { BoardMove::HistoryRecord.validate!(mixed.merge("expires" => stamp + 7200)) }

old = BoardMove::HistoryRecord.group_mail!(mixed).merge("time" => stamp - 3600, "imported_until" => stamp)
expired = BoardMove::NativeGroupMail.record(old, engine: engine, origin: mixed.fetch("origin"),
  signature: mixed.dig("data", "participants"))
raise "Expired mail returned" unless read.call(saved: [expired]) == [[], [BoardMove::NativeGroupMail::EXPIRED]]

members.each do |member|
  surviving = member == author ? [] : [expected.last.merge("id" => 13)]
  changed = [surviving, [BoardMove::NativeGroupMail::CHANGED] * (2 - surviving.size)]
  raise "Excluded identity accepted" unless read.call(include_ids: members - [member]) == changed
  db.snapshot(write: true) do
    result = db.query("UPDATE {prefix}#{table} SET #{registered}=#{registered}+1 WHERE #{pk}=#{Integer(member)}")
    raise "Expected exactly one synthetic account" unless result.affected_rows == 1
    raise "Reused identity accepted" unless read.call == changed
  end
  raise "Fixture did not roll back" unless original == accounts.call && read.call == [expected, []]
end
connection.close
puts "#{engine}: protected group letters, identity changes, exclusions, opt-in, expiry, limits and rollback passed"
