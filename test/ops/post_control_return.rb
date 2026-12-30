#!/usr/bin/env ruby
# Against the four-post isolated forum_move fixture with CHECK_POST_CONTROLS=yes.
# Each alteration is rolled back, including failed assertions.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"

class ControlSnapshot
  attr_reader :records
  def initialize
    @records = {}
  end

  def add(kind, post:, **fields)
    raise "Invalid or duplicate row" unless kind == "post_control" && !records.key?(post)
    records[post] = fields
  end
end

name, prefix = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use a synthetic board copy with its own local socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  name&.match?(/\Arb_trial\d+_\d+\z/) && prefix&.match?(/\Aqa\d+\z/) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"), database: name,
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Networking must be disabled" unless connection.query("SELECT @@skip_networking").rows == [[1]]
key = BoardMove::HistoryCipher.load!
profiles = %w[phpbb30 phpbb31 phpbb32 smf20 phpbb33 smf21 mybb18]
profiles.zip(%w[p30 p31 p32 s20 phpbb smf mybb]).each do |engine, suffix|
  db = BoardTransfer::Database.new(connection, "#{prefix}#{suffix}_")
  db.require_transactional!(["posts"]) unless engine.start_with?("smf")
  history = {}
  db.snapshot do
    BoardMove::NativeHistoryStore.new(db, engine, key).read do |row|
      history[row.fetch("post")] = row.fetch("data") if row["kind"] == "post_control"
    end
  end
  raise "Wrong source fixture" unless history.size == 4
  posts = history.keys.sort
  opener, first, guest, last = posts
  warnings = []
  capture = lambda do |saved = history, ids = posts|
    snapshot = ControlSnapshot.new
    bridge = BoardMove::PostControlTransfer.new(db, engine, issue: ->(*args) { warnings << args })
    bridge.export(snapshot, ids, saved)
    snapshot.records
  end
  baseline = history.transform_values { |row| row.slice(*BoardMove::PostControls::DEFAULTS.keys) }
  raise "Fixture lacks expected topology" unless baseline[guest]["reply_to"] == first && baseline[last]["reply_to"] == guest
  db.snapshot(write: true) do
    raise "Baseline mismatch" unless capture.call == baseline && warnings.empty?
    raise "Unretained parent" unless capture.call(history, [guest, last])[guest]["reply_to"].zero?
    stale = history.merge(guest => history[guest].merge("parent_identity" => "0" * 64))
    raise "Parent identity reuse" unless capture.call(stale)[guest]["reply_to"].zero?
    stale = history.merge(last => history[last].merge("identity" => "0" * 64))
    raise "Post identity reuse" unless capture.call(stale)[last] == capture.call({})[last]
    if engine.start_with?("phpbb")
      counters = db.query(<<~SQL).rows
        SELECT u.username,u.user_posts, SUM(p.post_postcount) FROM {prefix}posts p
        JOIN {prefix}users u ON u.user_id=p.poster_id WHERE p.post_id IN (#{posts.join(',')})
        AND u.user_id<>1 GROUP BY u.user_id, u.username, u.user_posts ORDER BY u.username
      SQL
      raise "Author totals changed" unless counters.map { |user, n, total| [user, n, total.to_i] } == [["Author", 1, 1], ["Host", 0, 0]]
      db.update("posts", "post_id", opener, post_edit_locked: 0, post_postcount: 1)
      db.update("posts", "post_id", first, enable_sig: 1)
      result = capture.call
      raise "Native change overwritten" unless result.fetch(opener) == baseline.fetch(opener).merge("edit_locked" => false, "counted" => true) &&
        result.fetch(first)["show_signature"]
    elsif engine == "mybb18"
      db.update("posts", "pid", last, replyto: first)
      raise "Parent reassignment overwritten" unless capture.call.fetch(last)["reply_to"] == first
      db.update("posts", "pid", last, replyto: guest)
      db.update("posts", "pid", guest, replyto: last)
      result = capture.call
      raise "Circular native replies" unless [guest, last].all? { |id| result.fetch(id)["reply_to"].zero? }
    else
      raise "Old link after owner change" unless capture.call({}).values.all? { |value| value == BoardMove::PostControls::DEFAULTS }
    end
  end
  db.snapshot { raise "Rollback failed" unless capture.call == baseline }
  puts "#{engine} verified return, changed identity, excluded parent and rollback"
end
connection.close
