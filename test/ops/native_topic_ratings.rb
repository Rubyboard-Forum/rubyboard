#!/usr/bin/env ruby
# Synthetic local MariaDB fixtures. Only a new disposable schema is changed.
require "tmpdir"
require "set"
require "securerandom"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history"

template, root, installer = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX", "MYBB_INSTALLER_SQL")
abort "Use synthetic fixtures and a Unix-only lab" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET")) &&
  template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && root&.match?(/\Aqa[0-9]+\z/) && installer && File.file?(installer)
stock_sql = File.read(installer)[/CREATE TABLE mybb_threadratings \(.*?\) ENGINE=MyISAM;/m]
abort "Need the stock MyBB threadratings installer definition" unless stock_sql
conn = Trilogy.new(socket:ENV.fetch("DB_SOCKET"), username:ENV.fetch("DB_USER"),
  password:(File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding:"utf8mb4")
abort "Networking must remain disabled" unless conn.query("SELECT @@skip_networking").rows == [[1]]

class RatingPackage
  attr_reader :rows, :history_key
  def initialize(cipher) = (@history_key, @rows = cipher, [])
  def add_history(row, preserved:)
    @rows << row
    row
  end
  def add(*) = nil
end
Accounts = Struct.new(:ids) do
  def guest?(row) = row.fetch("author").zero?
end

def check(value, error)
  raise error unless value
end

def fixture(conn, template, base, prefix, engine, shift, rating_sql)
  suffix, tables, usercols, topiccols, postcols = case engine
  when "mybb18"
    ["mybb", %w[users threads posts forums], %w[uid], %w[tid uid firstpost lastposteruid], %w[pid tid uid]]
  when "smf21"
    ["smf", %w[members topics messages boards settings], %w[id_member], %w[id_topic id_first_msg id_last_msg id_member_started id_member_updated], %w[id_msg id_topic id_member]]
  else
    ["phpbb", %w[users topics posts forums], %w[user_id], %w[topic_id topic_poster topic_first_post_id topic_last_post_id topic_last_poster_id], %w[post_id topic_id poster_id]]
  end
  db = BoardTransfer::Database.new(conn, prefix)
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{base}#{suffix}_#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{base}#{suffix}_#{table}")
  end
  if shift.positive?
    [usercols, topiccols, postcols].zip(tables.first(3)).each do |fields, table|
      changes = fields.map { |key| "#{key}=IF(#{key}>#{engine == 'phpbb33' ? 1 : 0},#{key}+#{shift},#{key})" }.join(",")
      db.query("UPDATE {prefix}#{table} SET #{changes}")
    end
  end
  db.query(rating_sql.sub("mybb_threadratings", "{prefix}threadratings").sub("ENGINE=MyISAM", "ENGINE=InnoDB")) if engine == "mybb18"
  db
end

def selected(db, engine)
  case engine
  when "mybb18"
    u,t,p,b = %w[users threads posts forums]; uid,tid,pid,fid = %w[uid tid pid fid]; vis="visible"; author="uid"
  when "smf21"
    u,t,p,b = %w[members topics messages boards]; uid,tid,pid,fid = %w[id_member id_topic id_msg id_board]; vis="approved"; author="id_member_started"
  else
    u,t,p,b = %w[users topics posts forums]; uid,tid,pid,fid = %w[user_id topic_id post_id forum_id]; vis="topic_visibility"; author="topic_poster"
  end
  topics = db.query("SELECT #{tid},#{author} FROM {prefix}#{t} WHERE #{vis}=1 ORDER BY #{tid}").rows
  members = db.query("SELECT #{uid} FROM {prefix}#{u} WHERE #{uid}>1 ORDER BY #{uid}").rows.flatten
  check(topics.size>=2 && members.size>=5,"Insufficient synthetic fixture")
  { topics:topics, members:members, forums:db.query("SELECT #{fid} FROM {prefix}#{b}").rows.flatten.to_set,
    posts:db.query("SELECT #{pid} FROM {prefix}#{p}").rows.flatten.to_set }
end

def export_rows(db, engine, cipher, scope, issue)
  package = RatingPackage.new(cipher)
  db.snapshot do
    history = BoardMove::NativeHistory.new(db,engine,package)
    history.export(members:scope[:members].to_set, forums:scope[:forums], posts:scope[:posts], topics:scope[:topics].map(&:first).to_set,issue:issue)
  end
  package.rows.select { |row| row["kind"] == "topic_rating" }
end

def move(db, engine, cipher, rows, members, topics, issue, commit:, fresh: false)
  db.snapshot(write:true,commit:commit) do
    history=BoardMove::NativeHistory.new(db,engine,RatingPackage.new(cipher))
    history.prepare
    if fresh
      BoardMove::NativeTopicRatings.new(db,engine).reject_orphan_votes!(topics.values)
    end
    rows.each do |row|
      history.write(row, accounts:Accounts.new(members), forums:{}, topics:topics, posts:{}, issue:issue)
    end
    history.finish
    [history.rating_restoration,history.approval_input]
  end
end

def active(db)
  db.query("SELECT tid,uid,rating,OCTET_LENGTH(ipaddress) FROM {prefix}threadratings ORDER BY tid,uid,rating").rows
end

schema = "rb_ratings57_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  Dir.mktmpdir("topic-ratings") do |dir|
    key=File.join(dir,"history")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"]=key
    cipher=BoardMove::HistoryCipher.load!
    warnings=[]
    issue=->(*parts) { warnings << parts }
    src=fixture(conn,template,root,"src_","mybb18",0,stock_sql)
    dest=fixture(conn,template,root,"dest_","mybb18",1000,stock_sql)
    intermediate=fixture(conn,template,root,"smf_","smf21",2000,stock_sql)
    ph=fixture(conn,template,root,"php_","phpbb33",3000,stock_sql)
    optout=fixture(conn,template,root,"out_","mybb18",4000,stock_sql)
    returned_target=fixture(conn,template,root,"return_","mybb18",5000,stock_sql)
    existing=fixture(conn,template,root,"existing_","mybb18",6000,stock_sql)
    [ [dest,"mybb18"], [intermediate,"smf21"], [ph,"phpbb33"], [optout,"mybb18"], [returned_target,"mybb18"], [existing,"mybb18"] ].each do |db,engine|
      BoardMove::NativeHistoryStore.new(db,engine,cipher).prepare!
    end
    # Refresh the cached table inventories after history preparation.
    dest=BoardTransfer::Database.new(conn,"dest_")
    intermediate=BoardTransfer::Database.new(conn,"smf_")
    ph=BoardTransfer::Database.new(conn,"php_")
    optout=BoardTransfer::Database.new(conn,"out_")
    returned_target=BoardTransfer::Database.new(conn,"return_")
    existing=BoardTransfer::Database.new(conn,"existing_")
    old=selected(src,"mybb18")
    t1,t2=old[:topics].first(2).map(&:first)
    author=old[:topics].first.last
    m1,m2,m3=old[:members].reject { |uid| old[:topics].map(&:last).include?(uid) }.first(3)
    original_votes=[[t1,m1,4],[t1,m2,2],[t2,m1,5],[t1,m3,1],[t1,m3,2],[t1,author,5],[t1,0,3],[t1,999,4],[999,m1,2],[t2,m2,0]]
    original_votes.each do |tid, uid, value|
      src.query("INSERT INTO {prefix}threadratings (tid,uid,rating,ipaddress) VALUES (#{tid},#{uid},#{value},X'C0000201')")
    end
    ENV["PRESERVE_COMMUNITY"]="no"
    check(export_rows(src,"mybb18",cipher,old,issue).empty?,"Source opt-out ignored")
    ENV["PRESERVE_COMMUNITY"]="yes"
    originals=export_rows(src,"mybb18",cipher,old,issue)
    check(originals.size==10 && originals.none? { |r| r["data"].key?("ipaddress") },"Rating extraction or IP exclusion incorrect")
    new_scope=selected(dest,"mybb18")
    member_map=old[:members].zip(new_scope[:members]).to_h
    topic_map=old[:topics].map(&:first).zip(new_scope[:topics].map(&:first)).to_h
    new_t1,new_t2=topic_map.values.first(2)
    ENV["RESTORE_TOPIC_RATINGS"]="yes"
    trial=move(dest,"mybb18",cipher,originals,member_map,topic_map,issue,commit:false,fresh:true)
    check(trial.first=={inserted:3,matched:0,conflicts:2,skipped:5},"Unexpected restored rating counts #{trial.first}")
    check(active(dest).empty?,"Rehearsal inserted live votes")
    applied=move(dest,"mybb18",cipher,originals,member_map,topic_map,issue,commit:true,fresh:true)
    check(applied==trial,"Trial decision changed after sequence allocation")
    expected=[[new_t1,member_map[m1],4,0],[new_t1,member_map[m2],2,0],[new_t2,member_map[m1],5,0]]
    check(active(dest)==expected,"Wrong destination identities, values or address bytes")
    check(dest.query("SELECT tid,numratings,totalratings FROM {prefix}threads WHERE tid IN (#{new_t1},#{new_t2}) ORDER BY tid").rows==[[new_t1,2,6],[new_t2,1,5]],"Rating counters incorrect")
    reread=export_rows(dest,"mybb18",cipher,new_scope,issue)
    check(reread.size==originals.size && reread.to_h { |r| [r["id"],r["data"]] }==originals.to_h { |r| [r["id"],r["data"]] },"Restored votes duplicated or original evidence changed")
    check(reread.count { |r| r["member"] && r["topic"] }==3,"Invalid/ambiguous ratings retained active association")
    # Account reuse, changed live rating and deletion must not reopen an old vote.
    dest.snapshot(write:true,commit:false) do
      dest.query("UPDATE {prefix}users SET regdate=1 WHERE uid=#{member_map[m1]}")
      changed=RatingPackage.new(cipher)
      BoardMove::NativeHistory.new(dest,"mybb18",changed).export(members:new_scope[:members].to_set,forums:new_scope[:forums],posts:new_scope[:posts],topics:new_scope[:topics].map(&:first).to_set,issue:issue)
      rates=changed.rows.select { |r| r["kind"]=="topic_rating" }
      check(rates.size==10 && rates.none? { |r| r["member"]==member_map[m1] },"Reused voter inherited protected or orphan live votes")
    end
    dest.snapshot(write:true,commit:false) do
      dest.query("UPDATE {prefix}threadratings SET rating=1 WHERE tid=#{new_t1} AND uid=#{member_map[m1]}")
      dest.query("DELETE FROM {prefix}threadratings WHERE tid=#{new_t2} AND uid=#{member_map[m1]}")
      changed=RatingPackage.new(cipher)
      BoardMove::NativeHistory.new(dest,"mybb18",changed).export(members:new_scope[:members].to_set,forums:new_scope[:forums],posts:new_scope[:posts],topics:new_scope[:topics].map(&:first).to_set,issue:issue)
      rates=changed.rows.select { |r| r["kind"]=="topic_rating" }
      check(rates.size==11 && rates.count { |r| r["member"]==member_map[m1] }==1 && rates.find { |r| r["member"]==member_map[m1] }.dig("data","rating")==1,"Changed/deleted vote was reopened")
    end
    dest.snapshot(write:true,commit:false) do
      # An edited title does not replace the first-post/thread identity.
      dest.query("UPDATE {prefix}threads SET subject='Edited synthetic title' WHERE tid=#{new_t1}")
      unchanged=RatingPackage.new(cipher)
      BoardMove::NativeHistory.new(dest,"mybb18",unchanged).export(members:new_scope[:members].to_set,forums:new_scope[:forums],posts:new_scope[:posts],topics:new_scope[:topics].map(&:first).to_set,issue:issue)
      check(unchanged.rows.count { |r| r["kind"]=="topic_rating" && r["topic"]==new_t1 }==2,"Title edit broke live rating identity")
      # Reusing a topic ID with another first post invalidates the proof.
      dest.query("UPDATE {prefix}threads SET firstpost=0 WHERE tid=#{new_t1}")
      changed=RatingPackage.new(cipher)
      BoardMove::NativeHistory.new(dest,"mybb18",changed).export(members:new_scope[:members].to_set,forums:new_scope[:forums],posts:new_scope[:posts],topics:new_scope[:topics].map(&:first).to_set,issue:issue)
      rates=changed.rows.select { |r| r["kind"]=="topic_rating" }
      check(rates.size==10 && rates.none? { |r| r["topic"]==new_t1 },"Reused topic inherited protected or orphan live votes")
    end
    # Existing rows cannot be adopted by a newly allocated topic ID.
    begin
      dest.snapshot(write:true,commit:false) do
        BoardMove::NativeTopicRatings.new(dest,"mybb18").reject_orphan_votes!([new_t1])
      end
      raise "Orphan guard missed native vote"
    rescue BoardMove::Invalid => e
      raise unless e.message.include?("Pre-existing rating")
    end
    # Explicitly unselected restore stores the archive, never active votes.
    ss=selected(optout,"mybb18")
    ENV["RESTORE_TOPIC_RATINGS"]="no"
    no_restore=move(optout,"mybb18",cipher,originals,old[:members].zip(ss[:members]).to_h,old[:topics].map(&:first).zip(ss[:topics].map(&:first)).to_h,issue,commit:true)
    check(no_restore.first.nil? && active(optout).empty?,"Restore opt-out wrote native votes")
    # Other profiles retain a protected owner-and-topic binding only.
    last_return = nil
    last_scope = nil
    [[intermediate,"smf21"],[ph,"phpbb33"]].each do |db,engine|
      scope=selected(db,engine)
      members=new_scope[:members].zip(scope[:members]).to_h
      topics=new_scope[:topics].map(&:first).zip(scope[:topics].map(&:first)).to_h
      ENV["RESTORE_TOPIC_RATINGS"]="yes"
      result=move(db,engine,cipher,reread,members,topics,issue,commit:true)
      returned=export_rows(db,engine,cipher,scope,issue)
      check(result.first.nil? && returned.size==10 && returned.count { |r| r["member"] && r["topic"] }==3,"Compatible links lost through #{engine}")
      last_return, last_scope = returned, scope
      puts "#{engine}: all originals retained, viable vote associations preserved, no native activation"
    end
    scope=selected(returned_target,"mybb18")
    final_members=last_scope[:members].zip(scope[:members]).to_h
    final_topics=last_scope[:topics].map(&:first).zip(scope[:topics].map(&:first)).to_h
    result=move(returned_target,"mybb18",cipher,last_return,final_members,final_topics,issue,commit:true,fresh:true)
    check(result.first[:inserted]==3 && active(returned_target).map { |_, _, score, length| [score,length] }==[[4,0],[2,0],[5,0]],"Ratings did not restore after cross-profile travel")
    # The low-level writer never overwrites an explicitly existing genuine vote.
    # The full target's stricter new-topic guard rejects a pre-existing row.
    scope=selected(existing,"mybb18")
    em=old[:members].zip(scope[:members]).to_h
    et=old[:topics].map(&:first).zip(scope[:topics].map(&:first)).to_h
    existing.query("INSERT INTO {prefix}threadratings (tid,uid,rating,ipaddress) VALUES (#{et[t1]},#{em[m1]},4,X'C0000201'),(#{et[t1]},#{em[m2]},5,X'C0000201')")
    result=move(existing,"mybb18",cipher,originals,em,et,issue,commit:true)
    check(result.first=={inserted:1,matched:1,conflicts:3,skipped:5},"Existing vote matching or conflict receipt incorrect")
    check(active(existing)==[[et[t1],em[m1],4,4],[et[t1],em[m2],5,4],[et[t2],em[m1],5,0]],"Existing rating rows or IP bytes overwritten")
    puts "mybb18: exact stock rating schema, changed IDs, no IP, trial/commit, counters, duplicates, own/guest/excluded votes, stale owner, deletion/edit, orphan guard, cross-profile return, matching conflicts and opt-out passed"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
