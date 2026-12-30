#!/usr/bin/env ruby
# Use the synthetic forum_move fixture containing registered and guest
# posts. Clone the native discussion and account tables to a fresh PREFIX;
# every edit rolls back and the temporary prefix is removed.
# DISPOSABLE_TEST=yes PREFIX=rb_post_identity_ TEMPLATE_PREFIX=qa228smf_ \
#   ruby test/ops/native_post_identity.rb smf21
require "trilogy"
require "delegate"
lib = File.expand_path("../../lib", __dir__)
lib = File.expand_path("../../../../outputs/rubyboard/lib", __dir__) unless File.exist?(File.join(lib, "board_transfer.rb"))
require File.join(lib, "board_transfer")
require File.join(lib, "board_transfer/database")
require File.join(lib, "board_move")
require_relative "../../lib/board_move/native_post_identity"

abort "Choose a disposable synthetic native discussion fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Choose an unused scratch prefix" unless db.table_names.empty?

def check(value, error)
  raise error unless value
end

class CountedQueries < SimpleDelegator
  attr_reader :post_queries

  def initialize(db)
    super(db)
    @post_queries = 0
  end

  def query(sql)
    @post_queries += 1 if sql.match?(/SELECT p\.(?:post_id|id_msg|pid),/)
    __getobj__.query(sql)
  end
end

smf = engine.start_with?("smf")
phpbb = engine.start_with?("phpbb")
post_table, post_key, post_topic, post_board, post_author, posted, guest_name, body, post_visible,
  topic_table, topic_key, topic_board, topic_visible, topic_views, member_table, member_key, registered, name_col, tables = if smf
    [*%w[messages id_msg id_topic id_board id_member poster_time poster_name body approved topics id_topic id_board approved num_views members id_member date_registered member_name],
      %w[messages topics boards members settings]]
  elsif phpbb
    state = engine == "phpbb30" ? "approved" : "visibility"
    [*%W[posts post_id topic_id forum_id poster_id post_time post_username post_text post_#{state} topics topic_id forum_id topic_#{state} topic_views users user_id user_regdate username],
      %w[posts topics forums users]]
  else
    [*%w[posts pid tid fid uid dateline username message visible threads tid fid visible views users uid regdate username],
      %w[posts threads forums users]]
  end
created = []
begin
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  identity = BoardMove::NativePostIdentity.new(db, engine)
  post_ids = db.query("SELECT #{post_key} FROM {prefix}#{post_table} WHERE #{post_visible}=1 ORDER BY #{post_key}").rows.flatten
  check(post_ids.size == 4, "Expected the four synthetic posts only")
  hidden_ids = db.query("SELECT #{post_key} FROM {prefix}#{post_table} WHERE #{post_visible}<>1").rows.flatten
  check(hidden_ids.all? { |id| identity.capture(id).nil? }, "Hidden or draft native fixture post acquired published identity")
  guest = phpbb ? 1 : 0
  author_ids = db.query("SELECT #{post_key},#{post_author} FROM {prefix}#{post_table}").rows.to_h
  guest_post = post_ids.find { |id| author_ids[id] == guest }
  post = post_ids.find { |id| author_ids[id] != guest }
  check(guest_post && post, "Expected guest and registered examples")
  author = author_ids.fetch(post)
  baseline = -> { post_ids.to_h { |id| [id, identity.capture(id)] } }
  original = baseline.call
  check(original.values.all? { |digest| digest.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(digest) } && original.values.uniq.size == post_ids.size,
    "Published native post identity absent or ambiguous")
  check(identity.capture(8_000_000).nil? && !identity.matches?(8_000_000, original.fetch(post)), "Missing native ID matched")
  check(!identity.matches?(post, nil) && !identity.matches?(post, "wrong") && !identity.matches?(post, "\xff".force_encoding("UTF-8")), "Invalid binding was accepted")
  check(!identity.matches?(guest_post, original.fetch(post)), "Different native post matched registered binding")

  db.snapshot do
    counted = CountedQueries.new(db)
    primed = BoardMove::NativePostIdentity.new(counted, engine)
    requested = (9_000_000..9_000_500).to_a + post_ids + [post_ids.first, nil, -1]
    primed.prime(requested)
    check(post_ids.to_h { |id| [id, primed.capture(id)] } == original && primed.capture(9_000_000).nil?, "Batched identity prefetch changed a post")
    check(post_ids.all? { |id| primed.matches?(id, original.fetch(id)) } && counted.post_queries == 3,
      "Primed lookups did not use bounded batch queries")
  end

  db.snapshot(write: true, commit: false) do
    scenario = lambda do |&block|
      db.query("SAVEPOINT native_post_change")
      begin
        block.call
      ensure
        db.query("ROLLBACK TO SAVEPOINT native_post_change")
        db.query("RELEASE SAVEPOINT native_post_change")
      end
      check(baseline.call == original, "Rollback did not restore native identities")
    end
    changed = ->(id) { !identity.matches?(id, original.fetch(id)) }
    scenario.call do
      primed = BoardMove::NativePostIdentity.new(db, engine).prime([post])
      check(primed.matches?(post, original.fetch(post)), "Initial prefetch failed")
      db.query("UPDATE {prefix}#{post_table} SET #{posted}=#{posted}+1 WHERE #{post_key}=#{post}")
      check(changed.call(post) && !changed.call(guest_post), "Reused post creation date matched or unrelated guest changed")
      primed.prime([post])
      check(!primed.matches?(post, original.fetch(post)), "Explicit prefetch refresh retained changed post identity")
    end
    scenario.call do
      db.update(post_table, post_key, guest_post, guest_name => "New guest attribution")
      check(changed.call(guest_post) && !changed.call(post), "Guest attribution change was not independently bound")
    end
    scenario.call do
      db.update(post_table, post_key, post, post_author => guest)
      check(changed.call(post), "Reassigned native post author matched prior identity")
    end
    scenario.call do
      db.query("UPDATE {prefix}#{member_table} SET #{registered}=#{registered}+1 WHERE #{member_key}=#{author}")
      check(changed.call(post) && !changed.call(guest_post), "Reused native account registration matched older post")
    end
    scenario.call do
      db.update(member_table, member_key, author, name_col => "Replaced login")
      check(changed.call(post), "Replaced native account name matched original")
    end
    scenario.call do
      db.query("DELETE FROM {prefix}#{member_table} WHERE #{member_key}=#{author}")
      check(identity.capture(post).nil? && !changed.call(guest_post), "Missing registered author matched or guest attribution was lost")
    end
    scenario.call do
      topic = db.query("SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}").rows.dig(0, 0)
      db.update(post_table, post_key, post, body => "Native body edit or fixed inline markers")
      db.query("UPDATE {prefix}#{topic_table} SET #{topic_views}=#{topic_views}+1 WHERE #{topic_key}=#{topic}")
      check(!changed.call(post), "Post edits/counters invalidated identity")
    end
    scenario.call do
      target = db.query(<<~SQL).rows.first
        SELECT #{topic_key},#{topic_board} FROM {prefix}#{topic_table}
        WHERE #{topic_key}<>(SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}) AND #{topic_visible}=1 LIMIT 1
      SQL
      check(target, "Need a second retained native topic")
      db.update(post_table, post_key, post, post_topic => target[0], post_board => target[1])
      check(!changed.call(post), "Legitimate move of same retained post changed binding")
    end
    scenario.call do
      db.update(post_table, post_key, post, post_visible => 0)
      check(identity.capture(post).nil?, "Unapproved or removed post retained binding")
    end
    scenario.call do
      topic = db.query("SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}").rows.dig(0, 0)
      db.update(topic_table, topic_key, topic, topic_visible => 0)
      check(identity.capture(post).nil?, "Unapproved or removed topic retained binding")
    end
    scenario.call do
      topic = db.query("SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}").rows.dig(0, 0)
      if engine == "smf20"
        first = db.query("SELECT id_first_msg FROM {prefix}topics WHERE id_topic=#{topic}").rows.dig(0, 0)
        db.update(post_table, post_key, first, icon: "moved")
      elsif engine == "smf21"
        db.update(topic_table, topic_key, topic, id_redirect_topic: 9_000_000)
      elsif phpbb
        db.update(topic_table, topic_key, topic, topic_moved_id: 9_000_000)
      else
        db.update(topic_table, topic_key, topic, closed: "moved|9000000")
      end
      check(identity.capture(post).nil?, "Moved-topic placeholder retained binding")
    end
    scenario.call do
      db.update(post_table, post_key, post, post_board => 60_000)
      check(identity.capture(post).nil?, "Inconsistent topic/post board retained binding")
    end
    scenario.call do
      db.query("DELETE FROM {prefix}#{post_table} WHERE #{post_key}=#{post}")
      check(identity.capture(post).nil?, "Deleted post retained original binding")
    end
    if smf
      scenario.call do
        board = db.query("SELECT id_board FROM {prefix}messages WHERE id_msg=#{post}").rows.dig(0, 0)
        db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('recycle_enable','1'),('recycle_board','#{board}') ON DUPLICATE KEY UPDATE value=VALUES(value)")
        check(identity.capture(post).nil?, "Native recycled post retained binding")
      end
    end
  end
  check(baseline.call == original, "Transaction rollback did not restore synthetic post identities")
  puts "#{engine}: native post/author identity, guest attribution, batch prefetch, same-post moves, edits, approvals, redirects, orphaning, account reuse and rollback passed"
ensure
  db.query("DROP TABLE #{created.map { |table| "{prefix}#{table}" }.join(',')}") if created.any?
  connection.close
end
