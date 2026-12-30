#!/usr/bin/env ruby
# Full private CLI writes/reads against newly created synthetic schemas.
# TEMPLATE_DB/PREFIX point only to prior synthetic stock profile fixtures.
# No native accounts, private messages or protected records are copied.
require "json"
require "open3"
require "tmpdir"
require "set"
require "trilogy"
require ENV.fetch("APPDIR") + "/lib/board_transfer"
require ENV.fetch("APPDIR") + "/lib/board_transfer/database"
require ENV.fetch("APPDIR") + "/lib/board_move"
require ENV.fetch("APPDIR") + "/lib/board_move/package"
require ENV.fetch("APPDIR") + "/lib/board_move/native_history_store"
require ENV.fetch("APPDIR") + "/lib/board_move/profile_record"
require ENV.fetch("APPDIR") + "/lib/board_move/content_comparison"

abort "Choose a fresh synthetic stock profile database" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Arb_biography47_[a-z0-9_]{1,30}\z/.match?(ENV.fetch("DB_NAME")) && File.socket?(ENV.fetch("DB_SOCKET"))
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic profile schema templates" unless template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
abort "Expected a fresh database" unless connection.query("SHOW TABLES").rows.empty?
cli = ENV.fetch("APPDIR") + "/bin/forum-move"


def check(value, error)
  raise error unless value
end

def clone_fixture(db, conn, template, prefix, engine)
  rows = conn.query("SELECT table_name FROM information_schema.tables WHERE table_schema='#{template}' AND table_type='BASE TABLE'").rows.flatten
  names = rows.filter_map { |name| name.delete_prefix(prefix) if name.start_with?(prefix) }.reject { |name| name.start_with?("rubyboard_") }
  names.each do |table|
    check(/\A[a-zA-Z0-9_]+\z/.match?(table), "Unexpected schema table name")
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{prefix}#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  catalogs = if engine.start_with?("phpbb")
    { "groups" => "WHERE group_name IN ('GUESTS','REGISTERED','REGISTERED_COPPA','GLOBAL_MODERATORS','ADMINISTRATORS','BOTS','NEWLY_REGISTERED')", "acl_options" => "", "config" => "" }
  elsif engine.start_with?("smf")
    { "membergroups" => "WHERE id_group<=7", "settings" => "" }
  else
    { "usergroups" => "WHERE gid<=7", "settings" => "" }
  end
  catalogs.each do |table, filter|
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{prefix}#{table} #{filter}")
  end
  # Copy only synthetic field definitions/languages, never profile data.
  if engine.start_with?("phpbb")
    %w[profile_fields profile_lang profile_fields_lang lang].each do |table|
      next unless names.include?(table)
      db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{prefix}#{table}")
    end
  elsif engine.start_with?("smf") && names.include?("custom_fields")
    db.query("INSERT INTO {prefix}custom_fields SELECT * FROM #{template}.#{prefix}custom_fields")
  end
  if engine.start_with?("phpbb")
    db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
    db.query("UPDATE {prefix}config SET config_value='photos' WHERE config_name='upload_path'")
    db.query("UPDATE {prefix}config SET config_value='faces' WHERE config_name='avatar_path'")
  elsif engine.start_with?("smf")
    db.query("UPDATE {prefix}settings SET value='photos' WHERE variable='attachmentUploadDir'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE variable IN ('custom_avatar_dir','avatar_directory')")
    db.query("UPDATE {prefix}settings SET value='0' WHERE variable IN ('recycle_board','recycle_enable')")
  else
    db.query("UPDATE {prefix}settings SET value='./photos' WHERE name='uploadspath'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE name='avatardir'")
  end
end


def archive_fields(engine, columns, member, prefix)
  columns.map do |column, label|
    {"type"=>"profile_archive","engine"=>engine,"field"=>"builtin:#{column}","label"=>label,"member"=>member,
      "personal"=>false,"value"=>"#{prefix} #{column} · café &amp; <literal> https://example.invalid",
      "fingerprint"=>BoardMove::BuiltinProfile.fingerprint(engine,column,label)}
  end
end

def canonical(rows)
  rows.sort_by { |row| row.values_at("member","engine","field") }
end

def fixture(path, stamp, fields)
  BoardMove::Package.new(path).write("rubyboard") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      writer = BoardTransfer::Writer.new(file,"rubyboard")
      writer.add("forum",id:1,name:"Profile board")
      writer.add("topic",id:1,title:"Profile thread",pinned:false,locked:false)
      %w[FixtureAlice FixtureBob].each_with_index do |member,index|
        writer.add("post",id:index+1,author:index+1,name:member,time:stamp+index,body:"Synthetic profile discussion")
      end
      writer.finish
    end
    out.add("section",id:1,name:"Profile section",position:1)
    out.add("branch",id:1,section:1,parent:0,position:1,description:"",access:"staff")
    %w[FixtureAlice FixtureBob].each_with_index do |member,index|
      out.add("member",id:index+1,name:member,time:stamp-1000,signature:"",status:"active")
    end
    fields.each { |row| out.add("profile_archive", **row.except("type")) }
  end
end

begin
  { "phpbb30"=>"p30", "phpbb31"=>"p31", "phpbb32"=>"p32", "phpbb33"=>"phpbb",
    "smf20"=>"s20", "smf21"=>"smf", "mybb18"=>"mybb" }.each_with_index do |(engine,suffix),index|
    next if ENV["ONLY_PROFILE"] && ENV["ONLY_PROFILE"] != engine
    prefix = "bp#{index}_"
    db = BoardTransfer::Database.new(connection,prefix)
    clone_fixture(db,connection,template,"#{base}#{suffix}_",engine)
    phpbb, smf = engine.start_with?("phpbb"), engine.start_with?("smf")
    person, pk, name, created = if phpbb
      %w[users user_id username user_regdate]
    elsif smf
      %w[members id_member member_name date_registered]
    else
      %w[users uid username regdate]
    end
    Dir.mktmpdir("builtin-profile-cli-") do |dir|
      root=Pathname.new(dir).realpath
      make_dir=->(label){root.join(label).tap{|path|path.mkdir(0o700)}}
      input,media=make_dir.call("input"),make_dir.call("media")
      %w[photos faces].each {|label|media.join(label).mkdir(0o700)}
      key_file=root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      key=BoardMove::HistoryCipher.load!(key_file.to_s)
      ENV["HISTORY_KEY_FILE"]=key_file.to_s
      definitions=BoardMove::BuiltinProfile::FIELDS
      fields=definitions.flat_map {|source,columns|archive_fields(source,columns,1,"Historic")}
      fixture(input,Time.now.to_i-120,fields)
      run=lambda do |action,path,apply:nil, protected:true, reject:false|
        env={"OFFLINE_COPY"=>"yes","PREFIX"=>prefix,"MEDIA_ROOT"=>media.to_s,"HISTORY_KEY_FILE"=>protected ? key_file.to_s : nil,
          "APPLY"=>apply,"RESTORE_PROFILE_FIELDS"=>"yes"}
        output,error,status=Open3.capture3(env,cli,action,engine,path.to_s)
        check(status.success? != reject,"Native CLI #{engine} #{action}: #{error}")
        check(!(output+error).include?("Historic user_"),"Review disclosed profile text")
        output
      end
      read=lambda do |label|
        output=make_dir.call(label)
        run.call("read",output)
        rows=[]
        BoardMove::Package.new(output).each {|row|rows<<row}
        [output,rows]
      end
      fallback=run.call("write",input,protected:false)
      check(fallback.include?("Unrestored profile value requires protected history"),"Unprepared omission lacks explanation")
      check(db.query("SELECT COUNT(*) FROM {prefix}#{person}").rows==[[0]],"Unprepared trial wrote member")
      run.call("prepare-history",key_file)
      trial=run.call("write",input)
      approval=trial[/APPLY=([a-f0-9]{64})/,1] || raise("Missing approval")
      check(db.query("SELECT COUNT(*) FROM {prefix}#{person}").rows==[[0]],"Trial wrote member")
      run.call("write",input,apply:"0"*64,reject:true)
      run.call("write",input,apply:approval)
      run.call("write",input,apply:approval,reject:true)
      ids=db.query("SELECT #{name},#{pk} FROM {prefix}#{person}").rows.to_h
      alice,bob=ids.values_at("FixtureAlice","FixtureBob")
      check(alice && bob,"Missing mapped owners")
      archives=fields.map{|row|row.merge("member"=>alice)}
      result,rows=read.call("return")
      pick=->(entries){canonical(entries.select{|row|row["type"]=="profile_archive" && row["field"].start_with?("builtin:")})}
      check(pick.call(rows)==canonical(archives),"Protected stock profile values lost or changed")
      comparison=BoardMove::ContentComparison.compare(input,result).fetch(:comparisons)
      check(comparison["profile_value"]=={matched:fields.size,missing:0,added:0} && !comparison.key?("profile_personal"),"Exact private profile comparison changed")
      encrypted=[]
      db.snapshot { BoardMove::NativeHistoryStore.new(db,engine,key).read { |row| encrypted << row if row["kind"]=="profile_archive" } }
      check(encrypted.size==fields.size,"Wrong protected archive count")
      check(db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history WHERE entry LIKE '%Historic %'").rows==[[0]],"Stock profile leaked in clear text")
      native=definitions.fetch(engine,{})
      current=archive_fields(engine,native,bob,"Current")
      native.each_key do |column|
        check(db.query("SELECT #{column} FROM {prefix}#{person} WHERE #{pk}=#{alice}").rows==[[""]],"Private archive installed in a native visible profile")
      end
      if current.any?
        db.update(person,pk,bob,current.to_h { |row| [row.fetch("field").delete_prefix("builtin:"), row.fetch("value")] })
      end
      _,rows=read.call("direct-stock")
      check(pick.call(rows)==canonical(archives+current),"Current native stock field value lost or changed")
      only=[]
      BoardMove::BuiltinProfile.new(db,engine).read(members:Set[alice], issue:->(*){}){|row|only<<row}
      check(only.empty?,"Excluded owner leaked in selected capture")
      # Replacing a direct native stock value, or a stock upgrade's equivalent
      # custom value, supersedes earlier archive evidence without installing it.
      field = if native.any?
        column=native.keys.first
        db.update(person,pk,alice,column=>"Native owner edit")
        "builtin:#{column}"
      else
        db.insert("profile_fields_data",user_id:alice,pf_phpbb_occupation:"Native owner edit",pf_phpbb_interests:"")
        "builtin:user_occ"
      end
      family=BoardMove::NativeProfileRecovery.family(engine)
      changed=archives.select{|row|row["field"]==field && BoardMove::NativeProfileRecovery.family(row["engine"])==family}
      _,rows=read.call("native-edit")
      actual=pick.call(rows)
      check(changed.any? && (changed & actual).empty? && (archives-changed-actual).empty?,"Native edit did not supersede only the matching old evidence")
      check(rows.any?{|row|row["type"]=="issue" && row["kind"]=="profile" && row["reason"].include?("Native profile field changed")},"Missing edit omission warning")

      if engine=="smf21"
        db.insert("themes",id_member:alice,id_theme:1,variable:"cust_loca",value:"Native location edit")
        _,rows=read.call("location-edit")
        stale=archives.find{|row|row["engine"]=="smf20" && row["field"]=="builtin:location"}
        check(!pick.call(rows).include?(stale),"SMF migrated location revived stale evidence")
      end
      # Definition/column changes with an otherwise empty native value also
      # invalidate the corresponding saved fallback. Use only disposable DDL.
      if native.any?
        column=native.keys.find{|name| "builtin:#{name}" != field} || native.keys.first
        if "builtin:#{column}" == field
          db.update(person,pk,alice,column=>"")
        end
        db.query("ALTER TABLE {prefix}#{person} MODIFY #{column} VARCHAR(220) NOT NULL DEFAULT ''")
        modified_field="builtin:#{column}"
      else
        db.query("ALTER TABLE {prefix}profile_fields_data MODIFY pf_phpbb_location VARCHAR(240) NOT NULL DEFAULT ''")
        modified_field="builtin:user_from"
      end
      _,rows=read.call("definition-edit")
      stale=archives.select{|row|row["field"]==modified_field && BoardMove::NativeProfileRecovery.family(row["engine"])==family}
      check(!stale.empty? && (pick.call(rows)&stale).empty?,"Native schema edit revived historical evidence")
      db.query("UPDATE {prefix}#{person} SET #{created}=#{created}+1 WHERE #{pk}=#{alice}")
      _,rows=read.call("owner-change")
      actual=pick.call(rows)
      check((archives&actual).empty? && (current-actual).empty?,"Changed owner inherited protected stock profile values")
      check(rows.any?{|row|row["type"]=="issue" && row["kind"]=="profile" && row["reason"].include?("owner changed")},"Owner change omitted without review")
      puts "#{engine}: #{archives.size} exact protected stock details, #{current.size} direct native columns, no native activation, rollback, replay, owner/field/definition guards passed"
    end
  end
ensure
  connection.close
end
