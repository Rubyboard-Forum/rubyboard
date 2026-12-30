#!/usr/bin/env ruby
# Clone only synthetic discussions/settings into an isolated test database.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_trial39_484 TEMPLATE_PREFIX=qa484 ruby test/ops/native_post_controls.rb
require "trilogy"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_post_controls"

profiles = { "phpbb30"=>"p30", "phpbb31"=>"p31", "phpbb32"=>"p32", "phpbb33"=>"phpbb", "smf20"=>"s20", "smf21"=>"smf", "mybb18"=>"mybb" }
abort "Unknown profile selection" unless (ARGV - profiles.keys).empty?
profiles = profiles.slice(*ARGV) if ARGV.any?
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose existing synthetic schemas and private socket" unless ENV["DISPOSABLE_TEST"]=="yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket:ENV.fetch("DB_SOCKET"),username:ENV.fetch("DB_USER"),
  password:(File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]),encoding:"utf8mb4")
abort "Private socket-only laboratory required" unless connection.query("SELECT @@skip_networking").rows==[[1]]

def check(value, error)
  raise error unless value
end

def rejects
  yield
  raise "Expected invalid control input"
rescue BoardMove::Invalid
  true
end

schema = "rb_post_controls49_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles.each do |engine,suffix|
    phpbb,smf = engine.start_with?("phpbb"),engine.start_with?("smf")
    if phpbb
      state = engine=="phpbb30" ? "approved" : "visibility"
      post,key,topic_id,forum_id,visible,topics,topic_key,topic_visible,forums =
        %W[posts post_id topic_id forum_id post_#{state} topics topic_id topic_#{state} forums]
      expected = %w[edit_locked counted show_signature]
    elsif smf
      post,key,topic_id,forum_id,visible,topics,topic_key,topic_visible,forums =
        %w[messages id_msg id_topic id_board approved topics id_topic approved boards]
      expected = []
    else
      post,key,topic_id,forum_id,visible,topics,topic_key,topic_visible,forums =
        %w[posts pid tid fid visible threads tid visible forums]
      expected = %w[show_signature reply_to]
    end
    tables = [post,topics,forums]
    tables << "settings" if smf
    prefix = "controls_#{suffix}_"
    db = BoardTransfer::Database.new(connection,prefix)
    tables.each do |table|
      source = "#{base}#{suffix}_#{table}"
      db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{source}")
      db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
      db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{source}")
    end
    db = BoardTransfer::Database.new(connection,prefix)
    warnings = []
    controls = -> { BoardMove::NativePostControls.new(db,engine,issue:->(*args){warnings<<args}) }
    reader = controls.call
    check(reader.supported==expected,"Unexpected physical controls for #{engine}")
    ids = db.query("SELECT #{key} FROM {prefix}#{post} WHERE #{visible}=1 ORDER BY #{key}").rows.flatten
    source = reader.read(ids)
    check(source.keys.sort==ids.sort && ids.size==4,"Published stock fixture changed")
    check(source.all? { |_,fields| fields.keys.sort==(["topic"]+expected).sort && fields.fetch("topic").positive? },"Incomplete published topic/control shape")
    hidden=db.query("SELECT #{key} FROM {prefix}#{post} WHERE #{visible}<>1").rows.flatten
    check(reader.read(hidden).empty? && reader.read([4_000_000_000]).empty?,"Hidden or absent post selected")
    [0,-1,"1",2**63,nil].each do |bad|
      rejects { reader.read([bad]) }
      rejects { reader.write(bad,{},source_id:1) }
      rejects { reader.write(ids.first,{},source_id:bad) }
    end
    [{"show_signature"=>1},{"edit_locked"=>nil},{"reply_to"=>-1},{"reply_to"=>2**63},{"topic"=>1},{counted:true}].each do |bad|
      rejects { reader.write(ids.first,bad,source_id:1) }
    end
    before=tables.to_h { |table| [table,db.query("SELECT * FROM {prefix}#{table}").rows] }

    db.snapshot(write:true,commit:false) do
      scenario=lambda do |&block|
        db.query("SAVEPOINT control_scenario")
        begin
          block.call
        ensure
          db.query("ROLLBACK TO SAVEPOINT control_scenario")
          db.query("RELEASE SAVEPOINT control_scenario")
        end
      end
      id=ids.first
      tid=source.fetch(id).fetch("topic")
      scenario.call do
        db.update(post,key,id,visible=>0)
        check(reader.read([id]).empty? && !reader.write(id,{"show_signature"=>true},source_id:1),"Unapproved post controls applied")
      end
      scenario.call do
        db.update(topics,topic_key,tid,topic_visible=>0)
        check(reader.read([id]).empty? && !reader.write(id,{"counted"=>false},source_id:1),"Unapproved topic controls applied")
      end
      if phpbb
        scenario.call do
          db.update(post,key,id,post_edit_locked:2,post_postcount:2,enable_sig:2)
          check(reader.read([id]).fetch(id)=={"topic"=>tid,"edit_locked"=>true,"counted"=>false,"show_signature"=>false},"Malformed native flags did not fail closed")
          check(reader.write(id,{"edit_locked"=>true,"counted"=>false,"show_signature"=>true},source_id:1),"Published controls refused")
          check(db.query("SELECT post_edit_locked,post_postcount,enable_sig FROM {prefix}posts WHERE post_id=#{id}").rows==[[1,0,0]],"Unsafe signature or wrong values")
          check(reader.write(id,{"edit_locked"=>false,"counted"=>true,"show_signature"=>false},source_id:1),"Explicit supported false/true update failed")
          check(db.query("SELECT post_edit_locked,post_postcount,enable_sig FROM {prefix}posts WHERE post_id=#{id}").rows==[[0,1,0]],"Exact post flag update failed")
          [topics,forums].each { |table| check(db.query("SELECT * FROM {prefix}#{table}").rows==before.fetch(table),"Controls changed native counter state") }
        end
        scenario.call do
          db.update(topics,topic_key,tid,topic_moved_id:tid+999)
          check(reader.read([id]).empty? && !reader.write(id,{"edit_locked"=>true},source_id:1),"Redirected topic controls applied")
        end
        if engine=="phpbb30"
          scenario.call do
            db.update(topics,topic_key,tid,forum_id:0,topic_type:3)
            db.query("UPDATE {prefix}posts SET forum_id=0 WHERE topic_id=#{tid}")
            check(reader.read([id]).fetch(id)["topic"]==tid,"Published global announcement omitted")
          end
        end
      elsif smf
        scenario.call do
          check(reader.write(id,{"show_signature"=>true,"edit_locked"=>true,"counted"=>false,"reply_to"=>0},source_id:1),"SMF topic-only verification failed")
          check(db.query("SELECT * FROM {prefix}#{post}").rows==before.fetch(post),"Unsupported SMF controls changed native row")
        end
        scenario.call do
          board=db.query("SELECT id_board FROM {prefix}topics WHERE id_topic=#{tid}").rows.dig(0,0)
          db.query("DELETE FROM {prefix}settings WHERE variable IN ('recycle_board','recycle_enable')")
          db.insert("settings",variable:"recycle_board",value:board.to_s)
          db.insert("settings",variable:"recycle_enable",value:"1")
          changed=controls.call
          check(changed.read([id]).empty? && !changed.write(id,{"edit_locked"=>true},source_id:1),"Recycled post acquired portable controls")
        end
        scenario.call do
          if engine=="smf20"
            first=db.query("SELECT id_first_msg FROM {prefix}topics WHERE id_topic=#{tid}").rows.dig(0,0)
            db.update(post,key,first,icon:"moved")
          else
            db.update(topics,topic_key,tid,id_redirect_topic:tid+999)
          end
          check(reader.read([id]).empty?,"SMF redirect post included")
        end
      else
        groups=source.group_by { |_,fields| fields.fetch("topic") }
        tid, group=groups.find { |_,entries| entries.size>=3 }
        same=group.map(&:first)
        opener=db.query("SELECT firstpost FROM {prefix}threads WHERE tid=#{tid}").rows.dig(0,0)
        child,parent=(same-[opener]).take(2)
        other=(ids-same).first
        check(child && parent && other,"Need a thread with opener and two replies plus a separate topic")
        scenario.call do
          db.update(post,key,child,replyto:parent,includesig:1)
          check(reader.read([child]).fetch(child)=={"topic"=>tid,"show_signature"=>true,"reply_to"=>parent},"Valid MyBB native fields omitted")
          check(reader.write(child,{"show_signature"=>true,"reply_to"=>parent},source_id:1),"MyBB supported controls refused")
          check(db.query("SELECT includesig,replyto FROM {prefix}posts WHERE pid=#{child}").rows==[[0,parent]],"Valid parent or hidden signature changed")
          [other,child,4_000_000_000].each do |invalid|
            db.update(post,key,child,replyto:invalid)
            check(reader.read([child]).fetch(child)["reply_to"]==0,"Invalid source parent emitted")
            check(reader.write(child,{"reply_to"=>invalid},source_id:1),"Safe fallback failed")
            check(db.query("SELECT replyto FROM {prefix}posts WHERE pid=#{child}").rows==[[0]],"Invalid native parent installed")
          end
          check(reader.write(opener,{"reply_to"=>child},source_id:1),"Firstpost fallback failed")
          check(reader.read([opener]).fetch(opener)["reply_to"]==0,"Thread opener gained parent")
          db.update(post,key,child,includesig:2)
          check(reader.read([child]).fetch(child)["show_signature"]==false,"Malformed MyBB signature flag visible")
        end
        [0,-1,-2].each do |state|
          scenario.call do
            db.update(post,key,parent,visible:state)
            db.update(post,key,child,replyto:parent)
            check(reader.read([child]).fetch(child)["reply_to"]==0,"Hidden, deleted or draft reply parent selected")
            check(reader.write(child,{"reply_to"=>parent},source_id:1),"Unsafe parent fallback failed")
            check(db.query("SELECT replyto FROM {prefix}posts WHERE pid=#{child}").rows==[[0]],"Unsafe parent written")
          end
        end
        scenario.call do
          db.update(topics,topic_key,tid,closed:"moved|999")
          check(reader.read([child]).empty? && !reader.write(child,{"reply_to"=>parent},source_id:1),"Moved topic controls applied")
        end
      end
    end
    check(warnings.any? && warnings.all? { |kind,id,reason| kind=="post_control" && id.is_a?(Integer) && reason.is_a?(String) },"Expected generic review issues")
    check(tables.all? { |table| db.query("SELECT * FROM {prefix}#{table}").rows==before.fetch(table) },"Native rollback left changes")
    # Old reduced schemas may lack one or all optional fields. A wrong type
    # is also unsupported, even if its textual value could be cast as zero.
    if phpbb
      db.query("ALTER TABLE {prefix}posts DROP COLUMN post_postcount, MODIFY post_edit_locked VARCHAR(10)")
      reduced=controls.call
      check(reduced.supported==["show_signature"] && reduced.read([id=ids.first]).fetch(id).keys.sort==%w[show_signature topic],"Reduced phpBB field shape")
    elsif !smf
      db.query("ALTER TABLE {prefix}posts DROP COLUMN includesig, MODIFY replyto VARCHAR(20)")
      reduced=controls.call
      check(reduced.supported.empty? && reduced.read([id=ids.first]).fetch(id).keys==["topic"],"Reduced MyBB field shape")
    end
    puts "#{engine}: typed post controls, published topic IDs, restrictive malformed defaults, safe writes and rollback, unsupported columns and applicable reply protection passed"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
