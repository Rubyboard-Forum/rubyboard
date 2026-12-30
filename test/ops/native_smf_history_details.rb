#!/usr/bin/env ruby
require "trilogy"
require "tmpdir"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history"

template, root = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose disposable synthetic sources and a private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && root&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket:ENV.fetch("DB_SOCKET"), username:ENV.fetch("DB_USER"),
  password:(File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding:"utf8mb4")
abort "Networking must be disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]

class DetailPackage
  attr_reader :rows, :history_key
  def initialize(cipher)
    @history_key, @rows = cipher, []
  end
  def add_history(row, preserved:)
    @rows << row
    row
  end
  def add(*) = nil
end

Accounts = Struct.new(:ids) do
  def guest?(_) = false
end

def check(value, error)
  raise error unless value
end

def fixture(conn, template, base, prefix, engine)
  suffix = engine == "smf20" ? "s20" : "smf"
  db = BoardTransfer::Database.new(conn, prefix)
  %w[members boards topics messages settings].each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{base}#{suffix}_#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{base}#{suffix}_#{table}")
  end
  db.query("CREATE TABLE {prefix}log_boards (id_member MEDIUMINT UNSIGNED NOT NULL, id_board SMALLINT UNSIGNED NOT NULL, id_msg INT UNSIGNED NOT NULL, PRIMARY KEY(id_member,id_board)) ENGINE=InnoDB")
  spider_hits = engine == "smf20" ? "SMALLINT UNSIGNED" : "INT"
  db.query("CREATE TABLE {prefix}log_spider_stats (id_spider SMALLINT UNSIGNED NOT NULL, page_hits #{spider_hits} NOT NULL, last_seen INT UNSIGNED NOT NULL, stat_date DATE NOT NULL, PRIMARY KEY(stat_date,id_spider)) ENGINE=InnoDB")
  db.query(<<~SQL)
    CREATE TABLE {prefix}log_subscribed (id_sublog INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
      id_subscribe MEDIUMINT UNSIGNED NOT NULL, id_member INT NOT NULL, old_id_group SMALLINT NOT NULL,
      start_time INT NOT NULL, end_time INT NOT NULL, status TINYINT NOT NULL, payments_pending TINYINT NOT NULL,
      pending_details TEXT NOT NULL, reminder_sent TINYINT NOT NULL, vendor_ref VARCHAR(255) NOT NULL,
      UNIQUE KEY(id_subscribe,id_member)) ENGINE=InnoDB
  SQL
  db
end

def selection(db)
  owner = db.query("SELECT id_member FROM {prefix}members WHERE id_member>0 ORDER BY id_member LIMIT 1").rows.dig(0,0)
  board = db.query("SELECT id_board FROM {prefix}messages WHERE approved=1 GROUP BY id_board ORDER BY COUNT(*) DESC LIMIT 1").rows.dig(0,0)
  posts = db.query("SELECT id_msg FROM {prefix}messages WHERE id_board=#{board} AND approved=1 ORDER BY id_msg").rows.flatten
  check(owner && board && posts.size > 1, "Synthetic board requires two posts")
  [owner, board, posts]
end

def links(selection)
  owner, forum, posts = selection
  { "member"=>Set[owner], "forum"=>Set[forum], "post"=>posts.to_set, "topic"=>Set.new, "actor"=>Set[owner] }
end

def exported(db,engine,cipher,selection,issue)
  package = DetailPackage.new(cipher)
  history = BoardMove::NativeHistory.new(db,engine,package)
  scope = links(selection)
  history.export(members:scope["member"],forums:scope["forum"],posts:scope["post"],topics:scope["topic"],issue:issue)
  package.rows.select { |row| BoardMove::SmfHistoryDetails::KINDS.include?(row["kind"]) }
end

schema = "rb_smf_details56_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("smf-details") do |dir|
    path = File.join(File.realpath(dir), "history")
    BoardMove::HistoryCipher.generate(path)
    ENV["HISTORY_KEY_FILE"] = path
    cipher = BoardMove::HistoryCipher.load!
    %w[smf20 smf21].each_with_index do |engine, index|
      dest_engine = engine == "smf20" ? "smf21" : "smf20"
      src = fixture(conn,template,root,"source#{index}_",engine)
      dest = fixture(conn,template,root,"dest#{index}_",dest_engine)
      source_sel, dest_sel = selection(src), selection(dest)
      owner, forum, posts = source_sel
      new_owner, new_forum, new_posts = dest_sel
      check(posts.size == new_posts.size, "Fixture boards have different published post counts")
      src.insert("log_boards", id_member:owner,id_board:forum,id_msg:posts.last+5)
      src.insert("log_spider_stats", stat_date:"2020-03-04",id_spider:3,page_hits:123,last_seen:1583300000)
      src.insert("log_subscribed", id_subscribe:12,id_member:owner,old_id_group:4,start_time:1500000000,end_time:1600000000,
        status:0,payments_pending:2,pending_details:"Synthetic secret should not migrate",reminder_sent:1,vendor_ref:"Synthetic vendor secret")
      warnings = []
      issue = ->(*args) { warnings << args }
      %w[PRESERVE_BOARD_READS PRESERVE_SUBSCRIPTIONS PRESERVE_CRAWLERS].each { |key| ENV[key]="no" }
      none = DetailPackage.new(cipher)
      check(BoardMove::SmfHistoryDetails.new(src,engine).export(none,links:links(source_sel)).empty? && none.rows.empty?,
        "Default source exported unselected private details")
      %w[PRESERVE_BOARD_READS PRESERVE_SUBSCRIPTIONS PRESERVE_CRAWLERS RESTORE_BOARD_READS].each { |key| ENV[key]="yes" }
      package = DetailPackage.new(cipher)
      tables = src.snapshot { BoardMove::SmfHistoryDetails.new(src,engine).export(package,links:links(source_sel)) }
      check(tables.sort == %w[log_boards log_spider_stats log_subscribed], "Source table inventory inaccurate")
      original = package.rows
      check(original.size==3 && original.none? { |r| r["data"].keys.any? { |key| %w[pending_details vendor_ref].include?(key) } },
        "Private detail extraction inaccurate or sensitive payment string included")
      mark = original.find { |r| r["kind"]=="smf_board_read" }
      check(mark["post"]==posts.last && mark.dig("data","id_msg")==posts.last+5, "Board-global marker did not map to same-board post")
      BoardMove::NativeHistoryStore.new(dest,dest_engine,cipher).prepare!
      dest = BoardTransfer::Database.new(conn,"dest#{index}_")
      mapping = posts.zip(new_posts.reverse).to_h
      # Rebase by a conservative destination prefix even when post order is reversed.
      write = lambda do |commit|
        dest.snapshot(write:true,commit:commit) do
          history = BoardMove::NativeHistory.new(dest,dest_engine,DetailPackage.new(cipher))
          history.prepare
          original.each do |row|
            history.write(row,accounts:Accounts.new({owner=>new_owner}),forums:{forum=>new_forum},topics:{},posts:mapping,issue:issue)
          end
          history.finish
          history.approval_input
        end
      end
      initial = dest.query("SELECT seq,entry FROM {prefix}rubyboard_history").rows
      trial = write.call(false)
      check(dest.query("SELECT seq,entry FROM {prefix}rubyboard_history").rows==initial && dest.query("SELECT COUNT(*) FROM {prefix}log_boards").rows==[[0]],"Trial changed native board or protected rows")
      applied = write.call(true)
      check(trial==applied,"Board read decision changed across review and commit")
      check(dest.query("SELECT id_member,id_board,id_msg FROM {prefix}log_boards").rows==[[new_owner,new_forum,new_posts.last]],
        "Reordered fully seen board did not restore equivalent latest native marker")
      check(dest.query("SELECT COUNT(*) FROM {prefix}log_subscribed").rows==[[0]] &&
        dest.query("SELECT COUNT(*) FROM {prefix}log_spider_stats").rows==[[0]],"Archived billing or crawler data gained active rows")
      stored = dest.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten
      check(stored.none? { |entry| entry.include?("Synthetic vendor") || entry.include?("pending_details") },"Secret or raw detail leaked")
      returned = dest.snapshot { exported(dest,dest_engine,cipher,dest_sel,issue) }
      check(returned.size==3 && original.to_h { |r| [r["kind"],r["data"]] }==returned.to_h { |r| [r["kind"],r["data"]] },
        "Original data changed or restored board marker duplicated")
      check(returned.find { |r| r["kind"]=="smf_board_read" }["post"]==new_posts.last,"Mapped board anchor missing")
      dest.snapshot(write:true,commit:false) do
        dest.update("members","id_member",new_owner,date_registered:1)
        changed = exported(dest,dest_engine,cipher,dest_sel,issue)
        check(changed.size==3 && changed.reject { |r| r["kind"]=="smf_spider_stat" }.none? { |r| r.key?("member") || r.key?("post") },
          "Account ID reuse carried private board or billing links")
      end
      puts "#{engine} → #{dest_engine}: opted-in exact historical data, redacted secrets, reversed-post mapping, archive rollback, safe board restore, no active billing/crawler rows and account reuse passed"
    end
    frontier = BoardMove::SmfHistoryDetails::Frontier.new([[10,100],[30,101],[20,102]])
    check(frontier.through(20)==[10,100] && frontier.through(30)==[20,102] && frontier.through(11).nil?,
      "Safe prefix frontier permitted an unseen source post")
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
