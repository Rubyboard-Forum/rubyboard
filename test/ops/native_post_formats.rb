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
require ENV.fetch("APPDIR") + "/lib/board_move/photo_layout"
require ENV.fetch("APPDIR") + "/app/models/board_image"
require "stringio"

abort "Choose a fresh synthetic post format database" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Arb_formats46_[a-z0-9_]{1,30}\z/.match?(ENV.fetch("DB_NAME")) && File.socket?(ENV.fetch("DB_SOCKET"))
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


def fixture(path, stamp, suffix: "", photos: true)
  bodies = [
    ["plain", "[b]literal café[/b]"],
    ["markdown", "**Camera** & *light*"],
    ["bbcode", "日本 [quote=FixtureAlice]literal café[/quote]"],
    ["plain", "Legacy style"],
    ["plain", "Guest original text"],
    ["plain", "Mutation target"],
    ["plain", "Authorship target"],
    ["plain", "Visibility target"],
    ["plain", "Duplicate target"],
    ["markdown", "[quote author=FixtureAlice link=msg=1 date=#{stamp}]Literal[/quote]\n{{photo:1}}\nUnder the bridge"]
  ]
  bodies.pop unless photos
  BoardMove::Package.new(path).write("rubyboard") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      writer = BoardTransfer::Writer.new(file,"rubyboard")
      writer.add("forum", id: 1, name: "Format forum#{suffix}")
      writer.add("topic", id: 1, title: "Format topic#{suffix}", pinned: false, locked: false)
      bodies.each_with_index do |(markup, body), index|
        fields = index == 3 ? {} : {markup: markup}
        writer.add("post", id: index+1, author: index==4 ? 0 : 1,
          name: index==4 ? "Guest fixture" : "FixtureAlice#{suffix}", time: stamp+index, body: body, **fields)
      end
      writer.finish
    end
    out.add("section", id: 1, name: "Format board#{suffix}", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    %w[FixtureAlice FixtureBob].each_with_index do |name, index|
      out.add("member", id: index+1, name: "#{name}#{suffix}", signature: "", status: "active", time: stamp-1000)
    end
    # Keep one old-format proof without settings alongside newer records.
    out.add("post_render", post: 1, source: { engine: "smf21", fields: { smileys_enabled: 1 } })
    out.add("post_render", post: 6, source: { engine: "phpbb33", fields: {
      enable_bbcode: 0, enable_smilies: 0, enable_magic_url: 0, bbcode_uid: "r2m9e9a1", bbcode_bitfield: "EQ==" } })
    if photos
      jpeg = BoardImage.process!(StringIO.new(File.binread(ENV.fetch("APPDIR") + "/public/icon.png")))
      out.image("image",jpeg,id:1,post:10,alt:"Format illustration")
      out.add("inline_photo", image: 1, post: 10, line: 2, body_sha256: Digest::SHA256.hexdigest(bodies[9][1]))
      out.add("quote_ref", post:3,target:1,line:1,column:"日本 ".bytesize,body_sha256: Digest::SHA256.hexdigest(bodies[2][1]))
    end
  end
  bodies
end

begin
  { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
    "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }.each_with_index do |(engine,suffix), index|
    next if ENV["ONLY_PROFILE"] && ENV["ONLY_PROFILE"] != engine
    prefix = "pf#{index}_"
    db = BoardTransfer::Database.new(connection,prefix)
    clone_fixture(db,connection,template,"#{base}#{suffix}_",engine)
    phpbb, smf = engine.start_with?("phpbb"), engine.start_with?("smf")
    posts, pk, owner, body, flag, visible, person, person_pk, person_name = if phpbb
      ["posts","post_id","poster_id","post_text","enable_smilies",engine=="phpbb30" ? "post_approved" : "post_visibility","users","user_id","username"]
    elsif smf
      %w[messages id_msg id_member body smileys_enabled approved members id_member member_name]
    else
      %w[posts pid uid message smilieoff visible users uid username]
    end
    Dir.mktmpdir("post-format-cli-") do |dir|
      root = Pathname.new(dir).realpath
      make_dir = ->(name) {root.join(name).tap{|path|path.mkdir(0o700)}}
      input, media = make_dir.call("input"), make_dir.call("media")
      %w[photos faces].each {|name|media.join(name).mkdir(0o700)}
      key_file = root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      key = BoardMove::HistoryCipher.load!(key_file.to_s)
      ENV["HISTORY_KEY_FILE"]=key_file.to_s
      stamp = Time.now.to_i - 120
      bodies = fixture(input,stamp)
      run = lambda do |action,path,apply:nil, protected:true, reject:false, restore:"no"|
        env = {"OFFLINE_COPY"=>"yes","PREFIX"=>prefix,"MEDIA_ROOT"=>media.to_s,"HISTORY_KEY_FILE"=>protected ? key_file.to_s : nil,"APPLY"=>apply}
        env["RESTORE_POST_SMILEYS"] = restore
        output,error,status = Open3.capture3(env,cli,action,engine,path.to_s)
        check(status.success? != reject,"Native CLI #{engine} #{action}: #{error}")
        output
      end
      read = lambda do |name,protected:true|
        output = make_dir.call(name)
        run.call("read",output,protected:protected)
        package = BoardMove::Package.new(output)
        rows, discussions = [], []
        package.each { |r| rows << r }
        BoardTransfer::Reader.new(package.discussions).each { |r| discussions << r if r["type"]=="post" }
        [discussions,rows]
      end
      unprepared = run.call("write",input,protected:false)
      check(unprepared.include?("explicit post formats"),"Optional fallback not reported")
      check(db.query("SELECT COUNT(*) FROM {prefix}#{posts}").rows==[[0]],"Unprepared trial wrote posts")
      run.call("prepare-history",key_file)
      trial = run.call("write",input)
      approval = trial[/APPLY=([a-f0-9]{64})/,1] || raise("Missing trial approval")
      check(db.query("SELECT COUNT(*) FROM {prefix}#{posts}").rows==[[0]],"Trial wrote posts")
      run.call("write", input, apply: approval, restore: "yes", reject: true)
      run.call("write",input,apply:"0"*64,reject:true)
      run.call("write",input,apply:approval)
      run.call("write",input,apply:approval,reject:true)
      discussions, rows = read.call("read")
      by_time = discussions.to_h{|row|[row["time"]-stamp,row]}
      proofs = rows.select{|row|row["type"]=="post_format"}.to_h{|row|[row.fetch("post"),row]}
      expected = by_time.reject{|key,_|key==3}.values.map{|row|row["id"]}.sort
      check(proofs.keys.sort==expected,"Missing explicit format: #{proofs.keys.inspect} vs #{expected.inspect}")
      rendering = rows.select { |r| r["type"] == "post_render" }.to_h { |r| r.fetch_values("post", "source") }
      check(rendering.keys.sort == [0, 3, 5].map { |i| by_time[i]["id"] }.sort, "Invented parser evidence from a fallback")
      check(rendering.fetch(by_time[0]["id"]).dig("fields", "smileys_enabled") == 1, "Original smileys lost")
      check(rendering.fetch(by_time[5]["id"]).dig("fields", "bbcode_uid") == "r2m9e9a1", "Original parser reference lost")
      check(rendering.fetch(by_time[3]["id"])["engine"] == engine, "First native import omitted parser settings")
      by_time.each do |i,row|
        check(BoardTransfer.original_body(row) == bodies[i][1], "Native text changed") unless i == 9
        next if i==3
        proof=proofs.fetch(row["id"])
        check(proof["markup"]==bodies[i][0] && proof["body_sha256"]==Digest::SHA256.hexdigest(BoardTransfer.original_body(row)),"Incorrect body format proof")
      end
      photo = rows.find{|r|r["type"]=="inline_photo"}
      check(photo && photo.fetch("post")==by_time[9]["id"] && photo["body_sha256"]==proofs.fetch(photo["post"])["body_sha256"],"Inline placement not bound to exact body")
      layout=BoardMove::PhotoLayout.new
      layout.add(photo)
      check(layout.take(photo["post"],BoardTransfer.original_body(by_time[9]),engine:engine,verified_markup:"markdown")=={2=>photo["image"]},"Exact photo placement rejected")
      quote = rows.find{|r|r["type"]=="quote_ref"}
      check(quote && quote["post"]==by_time[2]["id"] && quote["target"]==by_time[0]["id"] && quote["body_sha256"]==proofs.fetch(quote["post"])["body_sha256"],"Quote ref not bound to exact body")
      stored=[]
      db.snapshot {BoardMove::NativeHistoryStore.new(db,engine,key).read{|row|stored<<row if row["kind"]=="post_format"}}
      check(stored.size == expected.size && stored.count { |row| row.fetch("data").key?("render_source") } == 2 &&
        stored.all? { |row| row.fetch("data").except("render_source").keys.sort == %w[body_sha256 identity markup raw_sha256] }, "Protected metadata mismatch")
      run.call("read",make_dir.call("without-key"),protected:false,reject:true)
      # Any native setting which controls body semantics invalidates the proof,
      # even though its decoded textual content did not change.
      edited = by_time[0]["id"]
      if phpbb || smf
        # The decoded string is identical after this raw entity substitution.
        db.query("UPDATE {prefix}#{posts} SET #{body}=REPLACE(#{body},'literal','lit&#101;ral') WHERE #{pk}=#{edited}")
      else
        db.query("UPDATE {prefix}#{posts} SET #{body}=REPLACE(#{body},'literal','changed') WHERE #{pk}=#{edited}")
      end
      id=by_time[5]["id"]
      db.query("UPDATE {prefix}#{posts} SET #{flag}=1-#{flag} WHERE #{pk}=#{id}")
      # Changing attribution, hiding a post, or a duplicate authenticated
      # format claim must likewise cause omission, while others survive.
      bob=db.query("SELECT #{person_pk} FROM {prefix}#{person} WHERE #{person_name}='FixtureBob'").rows.dig(0,0)
      check(bob,"Missing fixture participant")
      db.query("UPDATE {prefix}#{posts} SET #{owner}=#{bob} WHERE #{pk}=#{by_time[6]['id']}")
      db.query("UPDATE {prefix}#{posts} SET #{visible}=0 WHERE #{pk}=#{by_time[7]['id']}")
      duplicate=stored.find{|row|row["post"]==by_time[8]["id"]}.merge("origin"=>SecureRandom.hex(16))
      db.snapshot(write:true,commit:true) do
        store=BoardMove::NativeHistoryStore.new(db,engine,key)
        store.read(writing:true){|_|}
        store.append(duplicate)
        store.finish
      end
      mutated_posts, mutated = read.call("mutated")
      if phpbb || smf
        altered = mutated_posts.find { |row| row["id"] == edited }
        check(BoardTransfer.original_body(altered) == bodies[0][1], "Raw spelling fixture changed decoded text")
      end
      actual=mutated.select{|r|r["type"]=="post_format"}.map{|r|r["post"]}
      lost=[0,5,6,7,8].map{|i|by_time[i]["id"]}
      check(actual.sort==(expected-lost),"Changed or ambiguous metadata carried through")
      changed = mutated.select { |r| r["type"] == "post_render" }.to_h { |r| r.fetch_values("post", "source") }
      check(changed.fetch(id)["engine"] == engine && changed.fetch(id).dig("fields", flag) == (engine == "mybb18" ? 0 : 1),
        "A native change must replace stale parser evidence")
      check(!changed.key?(by_time[7]["id"]), "Hidden post parser flags exposed")
      warnings=mutated.select{|r|r["type"]=="issue" && r["kind"]=="post_format"}.map{|r|r["id"]}
      check((lost-warnings).empty?,"Missing proof invalidation issue")
      # Standalone pure text: formats themselves should trigger history.
      pure=make_dir.call("text-only")
      fixture(pure,stamp+60,suffix:"Two",photos:false)
      trial=run.call("write",pure,restore:"yes")
      approval=trial[/APPLY=([a-f0-9]{64})/,1] || raise("Missing text-only approval")
      run.call("write",pure,apply:approval,restore:"yes")
      text_posts,text_rows=read.call("text-return")
      explicit=text_posts.select{|row|row["time"]>=stamp+60 && row["time"]!=stamp+63}.map{|row|row["id"]}
      check(explicit.size==8 && (explicit-text_rows.select{|r|r["type"]=="post_format"}.map{|r|r["post"]}).empty?,"Text-only proof omitted")
      saved = text_rows.select { |r| r["type"] == "post_render" && explicit.include?(r["post"]) }
      check(saved.size == 2, "Incorrect text-only rendering metadata")
      check(db.query("SELECT #{flag} FROM {prefix}#{posts} WHERE #{pk}=#{explicit.first}").rows == [[1]], "Missing native smiley preference") unless engine == "mybb18"
      puts "#{engine}: explicit formats, original settings, photo and quote placement, optional fallback, rollback, replay, invalidation and text-only return passed"
    end
  end
ensure
  connection.close
end
