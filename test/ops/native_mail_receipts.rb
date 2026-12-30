#!/usr/bin/env ruby
# Synthetic native SQL rehearsal. Only fresh scratch schemas in a Unix-only lab.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_source"
require_relative "../../lib/board_move/native_target"

class ReceiptPackage
  attr_reader :history_key, :rows
  def initialize(key, input=[]) = (@history_key, @input, @rows = key, input, [])
  def each(&block) = @input.each(&block)
  def add(kind, **fields) = @rows << fields.transform_keys(&:to_s).merge("type"=>kind)
  def add_history(*) = raise("Private receipt leaked into general history")
end

class ReceiptWriter < BoardMove::NativeTarget
  Accounts=Struct.new(:ids) do
    def guest?(*) = false
  end

  def install(rows, history, mapping, cipher)
    @package=ReceiptPackage.new(cipher,rows)
    @accounts=Accounts.new(mapping)
    @issues,@file_parents,@history=[],Set.new,history
    @inbox,@sent,@unread=Hash.new(0),Hash.new(0),Hash.new(0)
    @mail_copy_metadata={}
    @mail_filing_decisions,@mail_delivery_decisions=Digest::SHA256.new,Digest::SHA256.new
    @draft_links=BoardMove::NativeDraftLinks.new(@db,@engine,issue:method(:record_issue))
    rows.each { |row| message(row) }
    finish_mail_copy_metadata
    [@issues,@mail_deadline_decisions.hexdigest,@mail_delivery_decisions.hexdigest]
  end
end

class ReceiptReader < BoardMove::NativeSource
  def exported(key,members)
    @package,@members=ReceiptPackage.new(key),members
    @file_archive=BoardMove::NativeMailFileArchive::Reader.new(@db,@engine,issue:method(:issue),preserve:"no")
    history=BoardMove::NativeHistory.new(@db,@engine,@package)
    history.export(members:members,forums:Set.new,topics:Set.new,posts:Set.new,issue:method(:issue))
    messages(history)
    @package.rows.partition { |row| row["type"] != "issue" }
  end
end

def check(value,error)
  raise error unless value
end

def receipt(member,blind:false,read:false,at:nil,status:nil)
  row={"member"=>member,"blind"=>blind,"kept"=>true,"read"=>read}
  row["read_at"]=at if at
  row["state"]={"receipt"=>status} if status
  row
end

def envelope(id,now,copies,sent:true,details:nil)
  {"type"=>"mail_item","id"=>id,"sent"=>sent,"sender"=>1,"time"=>now-60,"subject"=>"Fixture #{id}",
    "body"=>"Receipt fixture #{id}","imported_until"=>now+300,"recipients"=>copies,"details"=>details}.compact
end

def read(db,engine,cipher,members)
  rows,issues=ReceiptReader.new(db,engine).exported(cipher,members)
  [rows.to_h { |row| [row["body"],BoardMove::MailItem.expand(row)] },issues]
end

def move(db,engine,cipher,rows,mapping,restore:,commit:false,prepared:true)
  ENV["RESTORE_MAIL_RECEIPTS"]=restore ? "yes" : "no"
  db.snapshot(write:true,commit:commit) do
    history=BoardMove::NativeHistory.new(db,engine,ReceiptPackage.new(cipher))
    history.prepare if prepared
    result=ReceiptWriter.new(db,engine).install(rows,history,mapping,cipher)
    history.finish
    result
  end
end

def current_copy(row,member) = row.fetch("recipients").find { |copy| copy["member"]==member }

template,prefix=ENV.values_at("TEMPLATE_DB","TEMPLATE_PREFIX")
abort "Use synthetic fixture templates and a Unix-only lab" unless ENV["DISPOSABLE_TEST"]=="yes" && File.socket?(ENV.fetch("DB_SOCKET")) &&
  template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && prefix&.match?(/\Aqa[0-9]+\z/)
conn=Trilogy.new(socket:ENV.fetch("DB_SOCKET"),username:ENV.fetch("DB_USER"),password:(File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]),encoding:"utf8mb4")
check(conn.query("SELECT @@skip_networking").rows==[[1]],"Socket-only disposable lab required")
schema="rb_mail_receipt59_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  {"phpbb30"=>"p30","phpbb31"=>"p31","phpbb32"=>"p32","phpbb33"=>"phpbb","smf20"=>"s20","smf21"=>"smf","mybb18"=>"mybb"}.each do |engine,suffix|
    db=BoardTransfer::Database.new(conn,"#{engine}_")
    phpbb=engine.start_with?("phpbb");mybb=engine=="mybb18"
    people,key,stamp,name,table,delivery,id,body=if phpbb
      %w[users user_id user_regdate username privmsgs privmsgs_to msg_id message_text]
    elsif mybb
      %w[users uid regdate username privatemessages privatemessages pmid message]
    else
      %w[members id_member date_registered member_name personal_messages pm_recipients id_pm body]
    end
    [table,delivery].uniq.each do |part|
      db.query("CREATE TABLE {prefix}#{part} LIKE #{template}.#{prefix}#{suffix}_#{part}")
      db.query("ALTER TABLE {prefix}#{part} ENGINE=InnoDB")
    end
    db.query("CREATE TABLE {prefix}#{people} (#{key} INT PRIMARY KEY, #{stamp} INT, #{name} VARCHAR(80)) ENGINE=InnoDB")
    mapping={1=>41,2=>42,3=>43};members=mapping.values.to_set
    members.each { |member| db.insert(people,key=>member,stamp=>100+member,name=>"Fixture#{member}") }
    cipher=BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    BoardMove::NativeHistoryStore.new(db,engine,cipher).prepare!
    db=BoardTransfer::Database.new(conn,"#{engine}_")
    now=Time.now.to_i
    detail={"engine"=>"mybb18","fields"=>{"smilieoff"=>0,"includesig"=>1,"icon"=>7}}
    rows=[envelope(1,now,[receipt(2,read:true,at:now-20,status:2),receipt(3,blind:true,status:1)],details:detail),
      envelope(2,now,[receipt(2,read:true,at:now-21,status:2)],sent:false),
      envelope(3,now,[receipt(2,read:true,status:2)]),
      envelope(4,now,[receipt(1,read:true,at:now-22,status:2)]),
      envelope(5,now,[receipt(2,read:true,status:1)]),
      envelope(6,now,[receipt(2)]),
      envelope(7,now,[receipt(2),receipt(3,blind:true,read:true,at:now-23,status:2)])]
    rows.each { |row| BoardMove::MailItem.validate!(row) }
    begin
      BoardMove::MailItem.validate!(rows.first.merge("sent_state"=>{"receipt"=>2}))
      raise "Sender receipt was accepted"
    rescue BoardMove::Invalid
    end
    begin
      bad=rows.first.merge("recipients"=>[receipt(2,status:1.0)])
      BoardMove::MailItem.validate!(bad)
      raise "Noninteger receipt accepted"
    rescue BoardMove::Invalid
    end
    ENV["RESTORE_MAIL_SMILEYS"]="yes"
    ENV["PRESERVE_MAIL_RECEIPTS"]="no"
    if mybb
      # Discover actual fresh MyBB status values only with explicit source opt-in.
      db.snapshot(write:true) do
        adapter=BoardMove::MailItem.adapter(db,engine)
        fresh=BoardMove::MailItem.remap(rows.first) { |member| mapping.fetch(member) }
        adapter.write(fresh,subject:"Fixture 1",issue:->(*) {}) { |*_| }
        db.query("UPDATE {prefix}privatemessages SET receipt=2 WHERE uid=42")
        db.query("UPDATE {prefix}privatemessages SET receipt=1 WHERE uid=43")
        disabled=read(db,engine,cipher,members).first.values.first
        check(disabled["recipients"].none? { |copy| copy.dig("state","receipt") },"Raw receipt captured without opt-in")
        ENV["PRESERVE_MAIL_RECEIPTS"]="yes"
        fresh=read(db,engine,cipher,members).first.values.first
        check(fresh["recipients"].map { |copy| copy.dig("state","receipt") }==[2,1] && !fresh["sent_state"],"Live MyBB receipt roles incorrect")
        db.query("UPDATE {prefix}privatemessages SET receipt=1 WHERE uid=41")
        check(read(db,engine,cipher,members).last.any? { |r| r["kind"]=="mail_receipt" },"Malformed sender receipt not reported")
        db.query("UPDATE {prefix}privatemessages SET receipt=8 WHERE uid=43")
        invalid=read(db,engine,cipher,members)
        check(!current_copy(invalid.first.values.first,43).dig("state","receipt") && invalid.last.any? { |r| r["kind"]=="mail_receipt" },"Unknown native receipt value accepted")
      end
      ENV["PRESERVE_MAIL_RECEIPTS"]="no"
    end
    move(db,engine,cipher,rows,mapping,restore:false)
    check(db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows==[[0]],"Unselected restore left copies")
    trial=move(db,engine,cipher,rows,mapping,restore:true)
    check(db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows==[[0]] && db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows==[[1]],"Trial mutated native or protected rows")
    result=move(db,engine,cipher,rows,mapping,restore:true,commit:true)
    check(result==trial,"Receipt approval decisions changed after sequence allocation")
    if mybb
      native=db.query("SELECT subject,uid,receipt,readtime FROM {prefix}privatemessages WHERE receipt<>0 ORDER BY subject").rows
      check(native==[["Fixture 1",42,2,now-20],["Fixture 4",41,2,now-22],["Fixture 7",43,2,now-23]],"Activated wrong receipt or read time: #{native}")
      check(db.query("SELECT DISTINCT smilieoff,includesig FROM {prefix}privatemessages WHERE subject='Fixture 1'").rows==[[0,0]],"Receipt changed smiley or signature fields")
    end
    returned,issues=db.snapshot { read(db,engine,cipher,members) }
    rows.each do |row|
      restored=returned.fetch(row["body"])
      check(restored["imported_until"]==row["imported_until"] && restored["details"]==row["details"] && restored["sent"]==row["sent"],"Deadline, smiley original or sender scope changed")
      check(restored["recipients"]==row["recipients"].map { |copy| copy.merge("member"=>mapping.fetch(copy["member"])) },"Original private receipt status or recipient visibility changed on #{engine}")
    end
    check(issues.none? { |r| r["kind"]=="mail_receipt" },"Unchanged protected receipts flagged")
    if mybb
      no_key=rows.first.except("imported_until").merge("id"=>8,"subject"=>"No proof fixture","body"=>"No proof fixture")
      db.snapshot(write:true) do
        history=BoardMove::NativeHistory.new(db,engine,ReceiptPackage.new(cipher))
        notices,*_=ReceiptWriter.new(db,engine).install([no_key],history,mapping,cipher)
        check(notices.any? { |r| r["kind"]=="mail_receipt" && r["reason"].include?("Prepare protected history") },"No missing-history receipt notice")
        check(db.query("SELECT DISTINCT receipt FROM {prefix}privatemessages WHERE subject='No proof fixture'").rows==[[0]],"Receipt activated without prepared history")
      end
      db.snapshot(write:true) do
        db.query("UPDATE {prefix}privatemessages SET receipt=0 WHERE subject='Fixture 1' AND uid=42")
        after,notes=read(db,engine,cipher,members)
        first=after.fetch(rows.first["body"])
        check(!current_copy(first,42).dig("state","receipt") && current_copy(first,43).dig("state","receipt")==1 && first["details"]==detail,
          "Cleared completed receipt was revived or changed another copy/smiley")
        check(notes.any? { |r| r["kind"]=="mail_receipt" },"Missing changed-receipt notice")
      end
      db.snapshot(write:true) do
        db.query("DELETE FROM {prefix}privatemessages WHERE subject='Fixture 7' AND uid=43")
        after=read(db,engine,cipher,members).first.fetch(rows.last["body"])
        check(!current_copy(after,43).dig("state","receipt") && !current_copy(after,43)["kept"],"Deleted BCC receipt regained a copy")
      end
      db.snapshot(write:true) do
        db.query("UPDATE {prefix}privatemessages SET readtime=#{now-1} WHERE subject='Fixture 1' AND uid=42")
        after=read(db,engine,cipher,members).first.fetch(rows.first["body"])
        check(!current_copy(after,42).dig("state","receipt") && current_copy(after,42)["read_at"]==now-1,"Changed read time revived protected receipt")
      end
    end
    db.snapshot(write:true) do
      db.query("UPDATE {prefix}#{table} SET #{body}='Changed private message' WHERE #{id}=(SELECT MIN(changed.#{id}) FROM (SELECT #{id} FROM {prefix}#{table}) changed)")
      after,notes=read(db,engine,cipher,members)
      check(!after.key?(rows.first["body"]) && notes.any? { |r| r["kind"]=="message_deadline" },"Edited letter bypassed earlier deadline or receipt proof")
    end
    puts "#{engine}: private receipt statuses, #{mybb ? 'completed-only native tracking' : 'protected fallback'}, mapped BCC/sender copies, smiley/deadline and rollback passed"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
