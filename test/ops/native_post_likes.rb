#!/usr/bin/env ruby
# Run only against the existing synthetic socket-only lab. Copy the native
# discussion/account tables into a separate disposable database and create
# the unmodified stock like, alert and task table definitions there.
require "trilogy"
require "securerandom"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_post_likes"

adapter = BoardMove::NativePostLikes
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic local fixtures only" unless ENV["DISPOSABLE_TEST"]=="yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) &&
  base&.match?(/\Aqa[0-9]+smf_\z/)
stock = File.read(ENV.fetch("SMF_SCHEMA"))
connection = Trilogy.new(socket:ENV.fetch("DB_SOCKET"),username:ENV.fetch("DB_USER"),
  password:(File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]),encoding:"utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows==[[1]]

def check(value, error)
  raise error unless value
end

def rejects
  yield
  raise "Expected invalid reaction operation"
rescue BoardMove::Invalid
  true
end

schema = "rb_post_likes50_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  db = BoardTransfer::Database.new(connection,"likes_")
  %w[messages topics boards members settings].each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{base}#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{base}#{table}")
  end
  %w[user_likes user_alerts background_tasks].each do |table|
    ddl = stock[/CREATE TABLE [a-z0-9_]+_#{table}\s*\(.*?\) ENGINE=InnoDB DEFAULT CHARSET=utf8 COLLATE=utf8_general_ci;/m]
    check(ddl, "Missing stock SMF 2.1 table definition")
    db.query(ddl.sub(/\ACREATE TABLE [a-z0-9_]+_#{table}/, "CREATE TABLE {prefix}#{table}"))
  end
  db = BoardTransfer::Database.new(connection,"likes_")
  post_ids = db.query("SELECT id_msg FROM {prefix}messages WHERE approved=1 ORDER BY id_msg").rows.flatten
  authors = db.query("SELECT id_msg,id_member FROM {prefix}messages").rows.to_h
  registered = post_ids.select { |id| authors[id].positive? }
  check(post_ids.size==4 && registered.size>=2, "Unexpected synthetic discussion fixture")
  source,target=registered.take(2)
  hidden=(post_ids-[source,target]).first
  author=authors.fetch(source)
  target_author=authors.fetch(target)
  stamp=Time.now.to_i-120
  accounts=BoardMove::NativeAccounts.new(db,"smf21",SecureRandom.hex(32))
  505.times do |index|
    accounts.add("id"=>index+1,"name"=>"LikeFixture#{index}","time"=>stamp-1000,"status"=>"restricted")
  end
  actors=accounts.ids.values
  check(db.query("SELECT COUNT(*) FROM {prefix}members WHERE is_activated=10 AND id_member IN (#{actors.join(',')})").rows==[[505]],"Disabled test owners missing")
  good=actors.take(501)
  excluded,future,uppercase=actors.values_at(501,502,503)
  orphan=16_777_215
  warning=[]
  make=-> {adapter.new(db,"smf21",issue:->(*args){warning<<args})}
  check(make.call.supported?,"Stock SMF21 like shape unavailable")
  db.query("DELETE FROM {prefix}settings WHERE variable='enable_likes'")
  db.insert("settings",variable:"enable_likes",value:"0")
  initial_settings=db.query("SELECT variable,value FROM {prefix}settings ORDER BY variable").rows
  initial_counts=db.query("SELECT id_msg,likes FROM {prefix}messages ORDER BY id_msg").rows
  existing=-> { db.query("SELECT content_id,content_type,id_member,like_time FROM {prefix}user_likes ORDER BY content_id,content_type,id_member").rows }
  check(existing.call.empty?,"Choose an unused synthetic like table")
  add=->(post,member,time,type="msg"){db.insert("user_likes",content_id:post,content_type:type,id_member:member,like_time:time)}
  db.snapshot(write:true,commit:false) do
    good.each_with_index{|member,index|add.call(source,member,index.zero? ? 0 : stamp)}
    add.call(source,author,stamp)
    add.call(source,orphan,stamp)
    add.call(source,excluded,stamp)
    add.call(source,future,Time.now.to_i+3600)
    add.call(source,uppercase,stamp,"MSG")
    add.call(source,good.first,stamp,"event")
    add.call(hidden,good.first,stamp)
    db.update("messages","id_msg",source,likes:1)
    db.update("messages","id_msg",hidden,approved:0)
    allowed=Set.new(good+[author,orphan,future,uppercase])
    rows=make.call.read(posts:[source,source,hidden,4_000_000_000],members:allowed).to_a
    expected=good.each_with_index.map{|member,index|{"post"=>source,"member"=>member,"time"=>index.zero? ? 0 : stamp}}
    check(rows==expected,"Batched valid retained native relationships changed")
    check(warning.any?{|kind,id,reason|kind=="post_like"&&id==source&&reason.include?("aggregate")},"Aggregate mismatch not reported")
    check(warning.any?{|_,id,reason|id==source&&reason.include?("5 invalid")},"Invalid or excluded source rows not reported")
    check(warning.any?{|_,id,_|id==hidden},"Hidden message omission not reviewed")

    add.call(target,good.first,stamp,"event")
    selected_posts={10=>target,11=>source,12=>hidden}
    selected_members={1=>good[0],2=>good[1],3=>target_author,4=>good[2]}
    writer=make.call
    before=existing.call
    check(writer.write({"type"=>"post_like","post"=>10,"member"=>1,"time"=>0},posts:selected_posts,members:selected_members),"First disabled native like owner not mapped")
    check(writer.write({"post"=>10,"member"=>2,"time"=>stamp},posts:selected_posts,members:selected_members),"Second native like owner not mapped")
    check(!writer.write({"post"=>10,"member"=>1,"time"=>stamp},posts:selected_posts,members:selected_members),"Duplicate reaction was replaced")
    check(!writer.write({"post"=>10,"member"=>3,"time"=>stamp},posts:selected_posts,members:selected_members),"Self-like was installed")
    check(!writer.write({"post"=>10,"member"=>4,"time"=>Time.now.to_i+3600},posts:selected_posts,members:selected_members),"Future reaction was installed")
    check(!writer.write({"post"=>11,"member"=>4,"time"=>stamp},posts:selected_posts,members:selected_members),"Existing native reactions were merged")
    check(!writer.write({"post"=>12,"member"=>4,"time"=>stamp},posts:selected_posts,members:selected_members),"Hidden destination accepted a reaction")
    check(!writer.write({"post"=>99,"member"=>4,"time"=>stamp},posts:selected_posts,members:selected_members),"Missing explicit post mapping accepted")
    check(!writer.write({"post"=>10,"member"=>99,"time"=>stamp},posts:selected_posts,members:selected_members),"Missing explicit member mapping accepted")
    [{post:10,member:1,time:stamp},{"post"=>0,"member"=>1,"time"=>stamp},{"post"=>10,"member"=>1,"time"=>-1},
      {"type"=>"other","post"=>10,"member"=>1,"time"=>stamp},{"post"=>10,"member"=>1,"time"=>stamp,"actor"=>1}].each do |bad|
      rejects {writer.write(bad,posts:selected_posts,members:selected_members)}
    end
    rejects {writer.write({"post"=>13,"member"=>4,"time"=>stamp},posts:selected_posts.merge(13=>target),members:selected_members)}
    rejects {writer.write({"post"=>10,"member"=>14,"time"=>stamp},posts:selected_posts,members:selected_members.merge(14=>good[0]))}
    check(db.query("SELECT likes FROM {prefix}messages WHERE id_msg=#{target}").rows==[[0]],"Like counter updated before final recount")
    check(writer.finish==2 && writer.finish==2,"Recount did not return accepted relationship total")
    check(db.query("SELECT likes FROM {prefix}messages WHERE id_msg=#{target}").rows==[[2]],"Exact accepted reaction counter not rebuilt")
    check((existing.call-before).sort==[[target,"msg",good[0],0],[target,"msg",good[1],stamp]].sort,"Unrelated/native prior reaction changed")
    rejects {writer.write({"post"=>10,"member"=>4,"time"=>stamp},posts:selected_posts,members:selected_members)}
    check(%w[user_alerts background_tasks].all?{|table|db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows==[[0]]},"Migration generated alerts or background tasks")
    check(db.query("SELECT variable,value FROM {prefix}settings ORDER BY variable").rows==initial_settings,"Like feature or permissions changed")
    check(db.query("SELECT COUNT(*) FROM {prefix}members WHERE is_activated=10 AND id_member IN (#{actors.join(',')})").rows==[[505]],"Reaction migration activated native accounts")
  end
  check(existing.call.empty? && db.query("SELECT id_msg,likes FROM {prefix}messages ORDER BY id_msg").rows==initial_counts,"Native rollback left reaction or aggregate changes")

  # Stock uniqueness must exist at write time. Read-only recovery from a
  # malformed reduced schema can still reject both ambiguous copies.
  db.query("ALTER TABLE {prefix}user_likes DROP PRIMARY KEY")
  db.snapshot(write:true,commit:false) do
    add.call(source,good[0],stamp)
    add.call(source,good[0],stamp+1)
    add.call(source,good[1],stamp)
    warning.clear
    rows=make.call.read(posts:[source],members:good).to_a
    check(rows==[{"post"=>source,"member"=>good[1],"time"=>stamp}],"Duplicate source like was silently selected")
    check(warning.any?{|_,_,reason|reason.include?("2 invalid")},"Duplicate source copies not reported")
    check(!make.call.write({"post"=>10,"member"=>1,"time"=>stamp},posts:{10=>target},members:{1=>good[0]}),"Nonunique destination accepted reaction")
  end
  db.query("ALTER TABLE {prefix}user_likes ADD PRIMARY KEY(content_id,content_type,id_member)")
  db.query("CREATE TABLE {prefix}notification_probe (n INT) ENGINE=InnoDB")
  db.insert("notification_probe",n:0)
  db.query("CREATE TRIGGER {prefix}like_probe AFTER INSERT ON {prefix}user_likes FOR EACH ROW UPDATE {prefix}notification_probe SET n=n+1")
  db.snapshot(write:true,commit:false) do
    check(!make.call.write({"post"=>10,"member"=>1,"time"=>stamp},posts:{10=>target},members:{1=>good[0]}),"Destination trigger was allowed to run")
    check(db.query("SELECT n FROM {prefix}notification_probe").rows==[[0]],"Notification probe triggered")
  end
  db.query("DROP TRIGGER {prefix}like_probe")

  # Model a reduced counter width to verify the capacity guard without
  # inserting 65,536 test rows. The stock unsigned smallint limit is 65,535.
  db.query("UPDATE {prefix}messages SET likes=0")
  db.query("ALTER TABLE {prefix}messages MODIFY likes TINYINT UNSIGNED NOT NULL DEFAULT 0")
  db.snapshot(write:true,commit:false) do
    writer=make.call
    mapping=good.take(256).each_with_index.to_h{|member,index|[index+1,member]}
    1.upto(256) do |member|
      accepted=writer.write({"post"=>10,"member"=>member,"time"=>stamp},posts:{10=>target},members:mapping)
      check(accepted==(member<=255),"Reduced native aggregate capacity not enforced")
    end
    check(writer.finish==255 && db.query("SELECT likes FROM {prefix}messages WHERE id_msg=#{target}").rows==[[255]],"Reduced aggregate recount overflow")
  end
  check(existing.call.empty?,"Capacity test left native reactions")
  db.query("ALTER TABLE {prefix}user_likes MODIFY like_time TINYINT UNSIGNED NOT NULL DEFAULT 0")
  db.snapshot(write:true,commit:false) do
    writer=make.call
    check(!writer.write({"post"=>10,"member"=>1,"time"=>stamp},posts:{10=>target},members:{1=>good[0]}),"Reduced time column accepted out-of-range timestamp")
    check(writer.write({"post"=>10,"member"=>1,"time"=>0},posts:{10=>target},members:{1=>good[0]}) && writer.finish==1,"Representable reduced destination refused")
  end
  db.query("ALTER TABLE {prefix}user_likes MODIFY content_type CHAR(2) NOT NULL")
  check(!make.call.supported?,"Unrepresentable native reaction discriminator accepted")
  db.query("ALTER TABLE {prefix}user_likes MODIFY content_type CHAR(6) NOT NULL")
  BoardMove::ENGINES.reject{|engine|engine=="smf21"}.each do |engine|
    unsupported=adapter.new(db,engine,issue:->(*){})
    check(!unsupported.supported? && unsupported.read(posts:[source],members:good).to_a.empty? &&
      !unsupported.write({"post"=>10,"member"=>1,"time"=>stamp},posts:{10=>target},members:{1=>good[0]}) && unsupported.finish==0,
      "Unsupported profile exposed SMF native likes")
  end
  db.query("ALTER TABLE {prefix}user_likes DROP COLUMN like_time")
  limited=make.call
  check(!limited.supported? && limited.read(posts:[source],members:good).to_a.empty?,"Reduced like schema misclassified")
  puts "smf21: 501 paged exact retained reactions, aggregate mismatch, invalid or excluded owners, hidden posts, duplicates, zero and future times, explicit mappings, disabled owners, count rebuild/capacity, trigger refusal, unread task/alert isolation, rollback and unsupported profiles passed"
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
