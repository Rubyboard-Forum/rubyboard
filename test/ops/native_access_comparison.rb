# Read the isolated, synthetic install with stock tables. No member details or
# forum names leave the test process. Compare at least one real guest decision.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_access_source"
require_relative "../../lib/board_move/phpbb_access_preview"
require_relative "../../lib/board_move/mybb_access_preview"
require_relative "../../lib/board_move/smf_access_preview"

abort "Use a stopped disposable install" unless ENV["DISPOSABLE_TEST"] == "yes" && ENV["OFFLINE_COPY"] == "yes"
engine = ARGV.fetch(0)
abort "Unknown profile" unless BoardMove::ENGINES.include?(engine)

class AccessSample
  attr_reader :rows

  def initialize
    @rows = []
  end

  def add(kind, **fields)
    row = fields.transform_keys(&:to_s).merge("type" => kind)
    raise "Unexpected field" unless (row["data"].keys & %w[password user_password forum_password user_passchg linkto redirect]).empty?
    @rows << BoardMove::AccessRecord.validate!(row)
  end
end

connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))
raise "Use a private socket" unless db.query("SELECT @@skip_networking").rows.first == [1]
policy, boards, reader = if engine.start_with?("phpbb")
  [BoardMove::PhpbbAccessPreview, "forums", "SELECT user_id FROM {prefix}users WHERE user_type=0 ORDER BY user_id LIMIT 10"]
elsif engine.start_with?("smf")
  [BoardMove::SmfAccessPreview, "boards", "SELECT id_member FROM {prefix}members WHERE is_activated=1 AND id_group NOT IN (1,2) ORDER BY id_member LIMIT 10"]
else
  [BoardMove::MybbAccessPreview, "forums", "SELECT uid FROM {prefix}users WHERE usergroup=2 ORDER BY uid LIMIT 10"]
end

db.snapshot do
  sample = AccessSample.new
  BoardMove::NativeAccessSource.new(db, engine).write(sample)
  tables = db.table_names.to_h { |name| [name, db.query("SELECT COUNT(*) FROM {prefix}#{name}").rows.first.first] }
  preview = policy.new(engine: engine, rows: sample.rows, tables: tables)
  forums = sample.rows.select { |row| row["table"] == boards }.map { |row| row["forum"] }
  raise "No sample forums" if forums.empty?
  [nil, *db.query(reader).rows.flatten].each_with_index do |member, index|
    results = forums.map { |forum| preview.rights(member: member, forum: forum) }
    totals = results.map { |r| r[:read].nil? ? :unknown : r[:read] ? :readable : :hidden }.tally
    notes = results.flat_map { |r| r[:notes] }.uniq
    puts JSON.generate(profile: engine, reader: index.zero? ? "guest" : "member sample #{index}", forums: forums.size, read: totals, notes: notes)
    raise "No determinate guest decision" if index.zero? && totals[:unknown] == forums.size
    raise "Missing evidence" if (notes & %i[invalid_evidence incomplete incomplete_evidence missing_evidence]).any?
  end
end
