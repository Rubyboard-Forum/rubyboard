#!/usr/bin/env ruby
# Use stock synthetic native schemas in an isolated Unix-only MariaDB lab.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_source"
require_relative "../../lib/board_move/native_target"

class SmileyPackage
  attr_reader :history_key, :rows
  def initialize(key) = (@history_key, @rows = key, [])
  def add(kind, **fields) = @rows << fields.transform_keys(&:to_s).merge("type" => kind)
  def add_history(*) = raise("Private letter details leaked into general history")
end

class SmileyWriter < BoardMove::NativeTarget
  Accounts = Struct.new(:ids) do
    def guest?(*) = false
  end

  def install(rows, history, mapping)
    @accounts = Accounts.new(mapping)
    @issues, @file_parents, @history = [], Set.new, history
    @inbox, @sent, @unread = Hash.new(0), Hash.new(0), Hash.new(0)
    @draft_links = BoardMove::NativeDraftLinks.new(@db, @engine, issue: method(:record_issue))
    rows.each { |row| message(row) }
    [@issues, @mail_deadline_decisions.hexdigest]
  end
end

class SmileyReader < BoardMove::NativeSource
  def exported(key, members)
    @package, @members = SmileyPackage.new(key), members
    @file_archive = BoardMove::NativeMailFileArchive::Reader.new(@db, @engine, issue: method(:issue), preserve: "no")
    history = BoardMove::NativeHistory.new(@db, @engine, @package)
    history.export(members:members, forums:Set.new, topics:Set.new, posts:Set.new, issue:method(:issue))
    messages(history)
    @package.rows.partition { |row| row["type"] != "issue" }
  end
end

def check(value, error)
  raise error unless value
end

def write(db, engine, cipher, mapping, rows, prepared:, restore:, commit: false)
  ENV["RESTORE_MAIL_SMILEYS"] = restore ? "yes" : "no"
  db.snapshot(write:true, commit:commit) do
    history=BoardMove::NativeHistory.new(db,engine,SmileyPackage.new(cipher))
    history.prepare if prepared
    result=SmileyWriter.new(db,engine).install(rows,history,mapping)
    history.finish
    result
  end
end

def letters(db, engine, cipher, members)
  result=SmileyReader.new(db,engine).exported(cipher,members)
  check(result.last.none? { |row| row.to_s.include?("PrivateOldEdit") },"Protected detail escaped into a notice")
  [result.first.to_h { |row| [row["body"],row] }, result.last]
end

template, prefix = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic fixture templates and a Unix-only lab" unless ENV["DISPOSABLE_TEST"] == "yes" && File.socket?(ENV.fetch("DB_SOCKET")) &&
  template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && prefix&.match?(/\Aqa[0-9]+\z/)
conn = Trilogy.new(socket:ENV.fetch("DB_SOCKET"),username:ENV.fetch("DB_USER"),
  password:(File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]),encoding:"utf8mb4")
check(conn.query("SELECT @@skip_networking").rows == [[1]],"Socket-only lab required")
schema="rb_mail_smileys58_#{SecureRandom.hex(6)}"
conn.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  conn.query("USE #{schema}")
  { "phpbb30"=>"p30", "phpbb31"=>"p31", "phpbb32"=>"p32", "phpbb33"=>"phpbb", "smf20"=>"s20", "smf21"=>"smf", "mybb18"=>"mybb" }.each do |engine,suffix|
    db=BoardTransfer::Database.new(conn,"#{engine}_")
    phpbb=engine.start_with?("phpbb")
    mybb=engine=="mybb18"
    supported=phpbb || mybb
    people,key,stamp,name,table,delivery,body,id = if phpbb
      %w[users user_id user_regdate username privmsgs privmsgs_to message_text msg_id]
    elsif mybb
      %w[users uid regdate username privatemessages privatemessages message pmid]
    else
      %w[members id_member date_registered member_name personal_messages pm_recipients body id_pm]
    end
    [table,delivery].uniq.each do |part|
      db.query("CREATE TABLE {prefix}#{part} LIKE #{template}.#{prefix}#{suffix}_#{part}")
      db.query("ALTER TABLE {prefix}#{part} ENGINE=InnoDB")
    end
    db.query("CREATE TABLE {prefix}#{people} (#{key} INT PRIMARY KEY, #{stamp} INT, #{name} VARCHAR(80)) ENGINE=InnoDB")
    mapping={1=>41,2=>42,3=>43}
    members=mapping.values.to_set
    members.each { |member| db.insert(people,key=>member,stamp=>100+member,name=>"Fixture#{member}") }
    cipher=BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    BoardMove::NativeHistoryStore.new(db,engine,cipher).prepare!
    db=BoardTransfer::Database.new(conn,"#{engine}_")
    now=Time.now.to_i
    enabled_phpbb={"engine"=>"phpbb33","fields"=>{"enable_smilies"=>1,"enable_bbcode"=>1,"enable_magic_url"=>1,"enable_sig"=>1,
      "bbcode_uid"=>"oldcode1","icon_id"=>7,"message_edit_reason"=>"PrivateOldEdit"}}
    enabled_mybb={"engine"=>"mybb18","fields"=>{"smilieoff"=>0,"includesig"=>1,"icon"=>9}}
    disabled_phpbb={"engine"=>"phpbb30","fields"=>{"enable_smilies"=>0,"icon_id"=>3}}
    disabled_mybb={"engine"=>"mybb18","fields"=>{"smilieoff"=>1,"icon"=>4}}
    unavailable={"engine"=>"phpbb33","fields"=>{"icon_id"=>5}}
    other={"engine"=>"smf21","fields"=>{"from_name"=>"EarlierName"}}
    rows=[enabled_phpbb,enabled_mybb,disabled_phpbb,disabled_mybb,unavailable,other,nil].each_with_index.map do |details,index|
      {"type"=>"mail_item","id"=>index+1,"sender"=>1,"sent"=>index != 1,"time"=>now-60,
        "imported_until"=>now+300,"subject"=>"Fixture","body"=>"Letter#{index}: ;) :) (end.)) &) [b]literal[/b] <b>safe</b> https://example.invalid/x",
        "recipients"=>[{"member"=>2,"blind"=>false,"kept"=>true,"read"=>false},{"member"=>3,"blind"=>true,"kept"=>true,"read"=>true}],
        "details"=>details}.compact
    end
    field_list=phpbb ? "enable_smilies,enable_bbcode,enable_magic_url,enable_sig,bbcode_uid,bbcode_bitfield,icon_id" : mybb ? "smilieoff,includesig,receipt,icon" : "from_name"
    safe=phpbb ? [0,0,0,0,"","",0] : mybb ? [1,0,0,0] : ["Fixture41"]
    active=phpbb ? [1,0,0,0,"","",0] : mybb ? [0,0,0,0] : safe
    # Compare exact native text and all other per-letter switches to an
    # unselected transfer. Only the selected field may differ.
    raw_defaults=nil
    db.snapshot(write:true) do
      history=BoardMove::NativeHistory.new(db,engine,SmileyPackage.new(cipher));history.prepare
      ENV["RESTORE_MAIL_SMILEYS"]="no"
      SmileyWriter.new(db,engine).install(rows,history,mapping);history.finish
      raw_defaults=db.query("SELECT #{body},#{field_list} FROM {prefix}#{table} ORDER BY #{id}").rows
      check(raw_defaults.all? { |r| r.drop(1)==safe },"Default writer activated metadata")
    end
    trial=write(db,engine,cipher,mapping,rows,prepared:true,restore:true)
    check(db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows==[[0]],"Dry run left native copies")
    check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows==[[1]],"Dry run left protected records")
    applied=write(db,engine,cipher,mapping,rows,prepared:true,restore:true,commit:true)
    check(trial==applied,"Approval decisions changed after native ID allocation")
    records=db.query("SELECT #{body},#{field_list} FROM {prefix}#{table} ORDER BY #{id}").rows
    check(records.map(&:first)==raw_defaults.map(&:first),"Smiley activation changed native inert body")
    if mybb
      records.each do |text, *_|
        check(text.include?(" ;) :) (end&#46;&#41;&#41; &#38;&#41; "), "MyBB smiley or closing punctuation changed")
        check(!text.match?(/&#\d+;\)/), "Encoded punctuation can be misread as a wink")
        check(!text.include?("https:") && !text.include?("[b]"), "MyBB formatting delimiters are active")
      end
    end
    check(records.all? { |r| r.drop(1)==(supported && r.first.match?(/\ALetter[01](?:[^a-zA-Z0-9]|$)|\A<t>Letter[01](?:[^a-zA-Z0-9]|$)/) ? active : safe) },"Wrong native flag or activated unrelated parser state")
    check(applied.first.count { |r| r["kind"]=="mail_smileys" }==6,"Missing private smiley handling notice")
    check(applied.first.none? { |r| r.to_s.include?("PrivateOldEdit") },"Review exposed private details")
    result=db.snapshot { letters(db,engine,cipher,members) }
    check(result.first.size==rows.size && result.last.none? { |r| r["kind"]=="mail_details" },"Lost protected letter details on unchanged return")
    rows.each do |row|
      returned=result.first.fetch(row["body"])
      check(returned["details"]==row["details"],"Original exact historical fields not recovered")
      check(returned["sender"]==41 && returned["sent"]==row["sent"] && returned["recipients"]==row["recipients"].map { |copy| copy.merge("member"=>mapping[copy["member"]]) },"Recipient or BCC scope changed")
    end
    stored=[]
    BoardMove::NativeHistoryStore.new(db,engine,cipher).read { |row| stored << row if row["kind"]=="mail_details" }
    check(stored.size==6 && stored.count { |row| row.dig("data","smileys")==true }==(supported ? 2 : 0),"Missing authenticated enabled baseline")
    if supported
      selected=db.query("SELECT #{id} FROM {prefix}#{table} WHERE #{body} LIKE '%Letter0%' ORDER BY #{id}").rows.flatten
      first=selected.first
      # Deleting a BCC copy can shrink but cannot widen the original audience.
      db.snapshot(write:true) do
        if phpbb
          db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{first} AND user_id=43")
        else
          db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{selected.join(',')}) AND uid=43")
        end
        after=letters(db,engine,cipher,members).first.fetch(rows.first["body"])
        check(after["details"]==enabled_phpbb && after["recipients"].none? { |copy| copy["member"]==43 && copy["kept"] },"Deleted blind copy regained audience or original lost")
      end
      # A parser flag, content or participant identity edit must invalidate
      # the active original and must never reset the earlier deadline.
      flag=phpbb ? "enable_smilies=0" : "smilieoff=1"
      parser=phpbb ? "enable_sig=1" : "includesig=1"
      ["UPDATE {prefix}#{table} SET #{flag} WHERE #{id}=#{first}",
        "UPDATE {prefix}#{table} SET #{parser} WHERE #{id}=#{first}",
        "UPDATE {prefix}#{table} SET #{body}='Changed letter' WHERE #{id}=#{first}",
        "UPDATE {prefix}#{people} SET #{stamp}=1 WHERE #{key}=42"].each do |change|
        db.snapshot(write:true) do
          db.query(change)
          after=letters(db,engine,cipher,members)
          check(!after.first.key?(rows.first["body"]) && after.last.any? { |r| r["kind"]=="message_deadline" },"Changed native letter retained an obsolete private proof")
        end
      end
      # A changed icon is genuinely current native evidence, while the
      # unchanged enabled switch alone must not replace protected originals.
      db.snapshot(write:true) do
        icon=phpbb ? "icon_id" : "icon"
        db.query("UPDATE {prefix}#{table} SET #{icon}=51 WHERE #{id} IN (#{selected.join(',')})")
        after=letters(db,engine,cipher,members).first.fetch(rows.first["body"])
        check(after.dig("details","fields",icon)==51 && after["details"]!=enabled_phpbb,"Edited native icon ignored")
      end
      # Without a prepared key this historical choice remains inactive.
      no_key=rows.first.except("imported_until").merge("id"=>8,"body"=>"No proof fixture")
      db.snapshot(write:true) do
        history=BoardMove::NativeHistory.new(db,engine,SmileyPackage.new(cipher))
        ENV["RESTORE_MAIL_SMILEYS"]="yes"
        issue,_=SmileyWriter.new(db,engine).install([no_key],history,mapping)
        check(issue.any? { |r| r["kind"]=="mail_smileys" && r["reason"].include?("Prepare protected history") },"No missing-key notice")
        check(db.query("SELECT #{field_list} FROM {prefix}#{table} WHERE #{body} LIKE '%No proof fixture%'").rows.all? { |r| r==safe },"Smileys activated without prepared history")
      end
    end
    puts "#{engine}: exact smiley choice #{supported ? 'restored' : 'archived'}, other fields inert, protected return, BCC scope, approval and rollback verified"
  end
ensure
  conn.query("DROP DATABASE #{schema}")
  conn.close
end
