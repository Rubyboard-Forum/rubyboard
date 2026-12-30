#!/usr/bin/env ruby
# Use a fresh installed disposable MyBB schema. Optional MYBB_ROOT boots the
# real PHP app over its local socket using the existing synthetic CLI harness.
require "tmpdir"
require "open3"
require "cgi"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/mail_item"
require_relative "../../lib/board_move/mybb_mail"

abort "Use DISPOSABLE_TEST=yes on a fresh isolated MyBB schema" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
PREFIX = ENV.fetch("PREFIX")
abort "Use a dedicated native prefix" unless /\A[a-zA-Z0-9_]{1,28}\z/.match?(PREFIX)
USERS = %w[FolderAlice FolderBob FolderClare FolderDave]
BASIC = BoardMove::MybbMailFolders::DEFAULT
SEND = "Sent café & archive"
BOB = 'Research & <notes> "café"'
BLIND = "Blind private archive"
LITERAL = "Archive &#91; and 'quote'"
REQUEST = File.expand_path("mybb_application_request.php", __dir__)
BRIDGE = File.expand_path("../../bin/forum-move", __dir__)


def assert(condition, message)
  raise message unless condition
end

def copy(id, kept: true, blind: false, read: false, **metadata)
  { "member" => id, "blind" => blind, "kept" => kept, "read" => read }.merge(metadata.transform_keys(&:to_s))
end

def item(id, sent, copies, stamp, **metadata)
  { "id" => id, "sender" => 1, "sent" => sent, "recipients" => copies, "time" => stamp+id,
    "body" => "Synthetic folder mail #{id} & café", "subject" => "Folders #{id}" }.merge(metadata.transform_keys(&:to_s))
end

def fixtures(stamp)
  [
    item(1,true,[copy(2,read:true,labels:[BOB],inbox:false,replied:true),copy(3,read:true,forwarded:true),copy(4,blind:true,labels:[BLIND],inbox:false)],stamp,sent_labels:[SEND]),
    item(2,true,[copy(2,labels:[BOB],inbox:false),copy(4,blind:true,kept:false)],stamp),
    item(3,false,[copy(2,labels:["Inbox tag"])],stamp),
    item(4,true,[copy(3,read:true,labels:["One","Two"],inbox:false,replied:true,forwarded:true,forwarded_message:true)],stamp,sent_labels:["First","Second"]),
    item(5,true,[copy(1,read:true,labels:["Ambiguous self received"],inbox:false,forwarded:true)],stamp,sent_labels:["Ambiguous self sent"]),
    item(6,true,[copy(1,read:true,labels:["Self received"],inbox:false,replied:true),copy(2)],stamp,sent_labels:["Self sent"]),
    item(7,true,[copy(3,kept:false)],stamp,sent_labels:[SEND]),
    item(8,true,[copy(2,read:true,forwarded_message:true)],stamp),
    item(9,true,[copy(2,read:true,labels:[LITERAL],inbox:false)],stamp),
    item(10,true,[copy(2,labels:['Bad$%%$Folder'],inbox:false)],stamp),
    item(11,true,[copy(2,replied:true)],stamp)
  ]
end

def portable(item)
  wanted = JSON.parse(JSON.generate(item))
  case item["id"]
  when 3 then wanted["recipients"].first.delete("labels")
  when 4
    wanted.delete("sent_labels")
    %w[labels inbox replied forwarded forwarded_message].each { |key| wanted["recipients"].first.delete(key) }
  when 5
    wanted.delete("sent_labels")
    %w[labels inbox].each { |key| wanted["recipients"].first.delete(key) }
  when 8 then wanted["recipients"].first.delete("forwarded_message")
  when 10 then %w[labels inbox].each { |key| wanted["recipients"].first.delete(key) }
  when 11 then wanted["recipients"].first.delete("replied")
  end
  wanted
end

def bridge(action,path,apply:nil,receipt:nil)
  out, err, status = Open3.capture3({ "OFFLINE_COPY"=>"yes", "MEDIA_ROOT"=>ENV["MYBB_ROOT"], "HISTORY_KEY_FILE"=>nil,
    "RESTORE_PROFILE_FIELDS"=>"no", "APPLY"=>apply, "RECEIPT"=>receipt&.to_s }, BRIDGE, action, "mybb18", path.to_s)
  raise "Bridge #{action} failed: #{err.strip}" unless status.success?
  out
end

def issues(output)
  output.lines.filter_map do |line|
    next unless line.start_with?("{")
    row = JSON.parse(line)
    row if row["kind"] == "message"
  end
end

def labels(db,owner)
  raw = db.query("SELECT pmfolders FROM {prefix}users WHERE uid=#{owner}").rows.dig(0,0)
  BoardMove::MybbMailFolders.parse(raw).to_h { |entry| [entry.id,entry.label] }
end

def app(actor, query, output: nil, entry: "private.php")
  html, err, status = Open3.capture3(ENV.fetch("PHP_BIN","php"), REQUEST, actor, entry, query)
  File.open(output,"wb",0o600) { |file| file.write(html) } if output
  assert(status.success? && !html.match?(/Fatal error|MyBB has experienced an internal SQL error|Uncaught Error/i) && !err.match?(/Fatal error|Uncaught Error/i), "Native PHP folder page failed for #{actor}")
  html
end

# Strict literal codec boundary checks independent of native database rows.
folder_codec = BoardMove::MybbMailFolders
assert(folder_codec.decode_label('Research &amp; &lt;notes&gt; &quot;café&quot;') == BOB, "Stock encoded label lost")
assert(folder_codec.decode_label('Archive &amp;#91; and &#39;quote&#39;') == LITERAL, "Literal entity was recursively decoded")
assert(folder_codec.decode_label('Emoji &#128512;') == "Emoji 😀", "Valid decimal Unicode lost")
[" &amp;test", "x"*101, "&#0;", "&#55296;", "&unknown;", "<script>", "Line&#10;break", "&#8232;", "&#160;", 'Bad$%%$Folder'].each do |raw|
  assert(folder_codec.decode_label(raw).nil?, "Unsafe folder value accepted")
end
assert(folder_codec.parse("#{BASIC}$%%$5**One$%%$5**Two").nil?, "Duplicate native folder ID accepted")

connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"),database: ENV.fetch("DB_NAME"),username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]),encoding:"utf8mb4")
db = BoardTransfer::Database.new(connection,PREFIX)
admin = ENV.fetch("MYBB_TEST_ADMIN","SmokeAdmin")
assert(db.query("SELECT username FROM {prefix}users").rows.flatten == [admin], "Use a fresh synthetic install")
assert(db.query("SELECT COUNT(*) FROM {prefix}privatemessages").rows.dig(0,0).zero?, "Fixture mail must initially be empty")
app(admin,"",entry:"index.php") if ENV["MYBB_ROOT"]
db.table_names.each do |table|
  current = db.query("SELECT ENGINE FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.dig(0,0)
  db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB") unless current == "InnoDB"
end

Dir.mktmpdir("mybb-folder-smoke") do |dir|
  root = Pathname.new(dir).realpath
  input, returned = %w[input returned].map { |name| root.join(name).tap { |path| path.mkdir(0o700) } }
  output = ENV["RESULT_DIR"] && Pathname.new(ENV.fetch("RESULT_DIR")).realpath
  if output
    assert(output.directory? && output.stat.owned? && (output.stat.mode & 0o077).zero? && output.children.empty?, "Use an empty private result directory")
    assert(!ENV["MYBB_ROOT"] || !output.to_s.start_with?(Pathname.new(ENV.fetch("MYBB_ROOT")).realpath.to_s+"/"), "Put output outside the native app")
  end
  stamp = Time.now.to_i - 60
  examples = fixtures(stamp)
  package = BoardMove::Package.new(input)
  package.write("rubyboard") do |out|
    BoardTransfer.new_file(package.discussions) do |file|
      discussion = BoardTransfer::Writer.new(file,"rubyboard")
      discussion.add("forum",id: 1,name:"Folder fixture")
      discussion.add("topic",id: 1,title:"Synthetic topic",pinned:false,locked:false)
      discussion.add("post",id: 1,author: 1,name: USERS.first,body:"Synthetic post",time: stamp)
      discussion.finish
    end
    out.add("section",id: 1,name:"Fixture category",position: 1)
    out.add("branch",id: 1,section: 1,parent: 0,position: 1,description:"",access:"staff")
    USERS.each_with_index { |name,index| out.add("member",id:index+1,name:name,time:stamp,signature:"",status:"active") }
    examples.each { |row| out.add("mail_item",**BoardMove::MailItem.validate!(row)) }
  end
  rehearsal = bridge("write",input)
  approval = rehearsal[/APPLY=([0-9a-f]{64})/,1] or raise "Missing native approval"
  assert(db.query("SELECT COUNT(*) FROM {prefix}users").rows.dig(0,0) == 1 && db.query("SELECT COUNT(*) FROM {prefix}privatemessages").rows.dig(0,0).zero?, "Folder rehearsal left native rows")
  receipt = root.join("receipt.jsonl")
  applied = bridge("write",input,apply:approval,receipt:receipt)
  assert(issues(rehearsal) == issues(applied), "Folder placement review changed between trial and commit")
  required = { 3=>"inbox placement", 4=>"one native folder", 5=>"self-addressed", 8=>"forwarded by its sender", 10=>"unrepresentable", 11=>"unread" }
  required.each { |id,reason| assert(issues(applied).any? { |row| row["id"] == id && row["reason"].include?(reason) }, "Missing placement/status issue for #{id}") }
  assert(issues(applied).any? { |row| row["id"] == 4 && row["reason"].include?("both markers") }, "Missing conflicting status issue")
  ids = receipt.readlines.map { |line| JSON.parse(line) }.filter_map { |row| [row["source"],row["destination"]] if row["kind"] == "member" }.to_h
  alice,bob,clare,dave = (1..4).map { |id| ids.fetch(id) }
  native = db.query("SELECT pmid,uid,folder,status,recipients,subject,statustime FROM {prefix}privatemessages ORDER BY pmid").rows
  by_subject = native.group_by { |row| row[5] }
  folder_names = ids.values.to_h { |id| [id,labels(db,id)] }
  names_for = ->(owner) { folder_names.fetch(owner).values.compact.sort }
  assert(names_for.call(alice) == [SEND,"Self received","Self sent"].sort && names_for.call(bob) == [BOB,LITERAL].sort && names_for.call(clare).empty? && names_for.call(dave) == [BLIND], "Unrepresentable or another user's folder created")
  assert(native.all? { |row| row[6] == 0 }, "Unknown reply/forward time fabricated")
  assert(by_subject.fetch("Folders 1").map { |_,owner,folder,status,*| [owner,folder_names[owner][folder],status] }.sort == [[alice,SEND,1],[bob,BOB,3],[clare,nil,4],[dave,BLIND,0]].sort, "Native folder or action state changed")
  first = by_subject.fetch("Folders 1")
  first.each do |_,owner,folder,status,serialized,*|
    to,bcc = BoardMove::MybbMail::AddressList.parse(serialized,fallback:0)
    assert(to == [bob,clare].sort && bcc == ([alice,dave].include?(owner) ? [dave] : []), "Folder metadata widened BCC visibility")
  end
  assert(by_subject.fetch("Folders 2").none? { |row| row[1] == dave }, "Lost blind copy reappeared")
  assert(by_subject.fetch("Folders 5").map { |row| row.values_at(1,2,3) }.sort == [[alice,1,4],[alice,2,1]], "Ambiguous self mail did not preserve distinct conventional roles")
  counters = db.query("SELECT uid,totalpms,unreadpms FROM {prefix}users WHERE uid IN (#{ids.values.join(',')})").rows.to_h { |uid,total,unread| [uid,[total,unread]] }
  calculated = ids.values.to_h { |uid| [uid,[native.count { |row| row[1] == uid },native.count { |row| row[1] == uid && row[2] == 1 && row[3] == 0 }]] }
  assert(counters == calculated && counters.fetch(dave).last.zero?, "Native unread count included custom folder mail")

  bridge("read",returned)
  returned_mail = []
  BoardMove::Package.new(returned).each do |row|
    returned_mail << BoardMove::MailItem.expand(row) if %w[message mail_item].include?(row["type"]) && row["subject"].to_s.start_with?("Folders ")
  end
  assert(returned_mail.size == examples.size,"Round-trip mail count changed")
  examples.each do |original|
    wanted = BoardMove::MailItem.remap(portable(original)) { |id| ids.fetch(id) }
    actual = returned_mail.find { |row| row["subject"] == wanted["subject"] }
    assert(actual,"Missing folder mail")
    assert(actual.slice("body","time","sent","sent_labels") == wanted.slice("body","time","sent","sent_labels"),"Sent copy or text changed")
    assert(actual.fetch("recipients").sort_by { |copy| copy["member"] } == wanted.fetch("recipients").sort_by { |copy| copy["member"] }, "Copy-specific metadata changed for #{wanted['subject']}")
  end

  if ENV["MYBB_ROOT"]
    save = ->(name) { output&.join("#{name}.html") }
    bob_folder = folder_names.fetch(bob).key(BOB)
    alice_folder = folder_names.fetch(alice).key(SEND)
    dave_folder = folder_names.fetch(dave).key(BLIND)
    held = app(USERS[1],"fid=#{bob_folder}",output:save.call("held-bob"))
    assert(held.match?(/do not have permission/i) && !held.include?("Folders 1"), "Held imported account accessed a private custom folder")
    ids.values.each { |id| db.update("users","uid",id,usergroup:2,displaygroup:0,receivepms:1) }
    app(admin,"",entry:"rebuild",output:save.call("reviewed-rebuild"))
    bob_page = app(USERS[1],"fid=#{bob_folder}",output:save.call("bob-folder"))
    assert(bob_page.include?("Folders 1") && bob_page.include?("Folders 2") && bob_page.include?("re_pm.png") && bob_page.include?("new_pm.png"), "Native folder or replied/unread icons missing")
    assert(bob_page.include?("&lt;notes&gt;") && !bob_page.include?("<notes>") && !bob_page.include?(BLIND), "Native label not escaped or another owner's label leaked")
    alice_page = app(USERS[0],"fid=#{alice_folder}",output:save.call("alice-folder"))
    assert(alice_page.include?("Folders 1") && alice_page.include?("Folders 7") && !alice_page.include?(BLIND), "Moved sender folder changed ownership")
    clare_page = app(USERS[2],"fid=0",output:save.call("clare-inbox"))
    assert(clare_page.include?("Folders 1") && clare_page.include?("fw_pm.png"), "Forwarded inbox icon missing")
    blind_page = app(USERS[3],"fid=#{dave_folder}",output:save.call("dave-folder"))
    assert(blind_page.include?("Folders 1") && !blind_page.include?("Folders 2"), "Deleted BCC copy appeared")
    bob_pmid = first.find { |row| row[1] == bob }.first
    dave_pmid = first.find { |row| row[1] == dave }.first
    [[USERS[0],bob_pmid],[USERS[1],dave_pmid]].each do |actor,pmid|
      page = app(actor,"action=read&pmid=#{pmid}",output:save.call("wrong-copy-#{actor}"))
      assert(page.include?("Invalid PM") && !page.include?("Synthetic folder mail"), "Native folder grant introduced another reader")
    end
  end

  # Direct native edge metadata. These changes are to the same disposable
  # fixture after its private bridge and actual-app round trip.
  notes=[]
  note=->(kind,id,reason) { notes << [kind,id,reason] }
  address=BoardMove::MybbMail::AddressList.dump([bob],[])
  orig=db.query("SELECT pmfolders FROM {prefix}users WHERE uid=#{bob}").rows.dig(0,0)
  db.update("users","uid",bob,pmfolders:orig+'$%%$90**Repeated$%%$91**Repeated$%%$92**&unknown;$%%$93**<script>$%%$94**&#0;$%%$95**'+('x'*101))
  [90,92,93,94,95,96].each do |folder|
    db.insert("privatemessages", uid:bob,fromid:alice,toid:bob,folder:folder,status:1,subject:"Unrepresentable #{folder}",message:"Retained old copy",dateline:stamp,recipients:address)
  end
  db.insert("privatemessages",uid:bob,fromid:alice,toid:bob,folder:5,status:2,subject:"Legacy status",message:"Old read marker",dateline:stamp,recipients:address)
  read_rows=[]
  adapter=BoardMove::MybbMail.new(db,"mybb18")
  db.snapshot { adapter.read(members:ids.values.to_set,decode:->(value){value},plain:->(value,_){value},issue:note) { |row| read_rows<<row } }
  bad=read_rows.select { |row| row["subject"].start_with?("Unrepresentable ") }
  assert(bad.size == 6 && bad.all? { |row| row["recipients"].first["kept"] && !row["recipients"].first.key?("labels") }, "Malformed native folder caused loss or unauthorized metadata")
  assert(notes.count { |_,_,reason| reason.include?("custom folder has missing") } >= 6 && notes.any? { |_,_,reason| reason.include?("legacy read status") }, "Missing native folder/status omission issues")
  assert(notes.none? { |_,_,reason| [BOB,BLIND,"Repeated","<script>"].any? { |secret| reason.include?(secret) } }, "Private folder name leaked in issues")
end
connection.close
puts "mybb18: owner folders, retained markers, safe fallback, private addressing, native counters and application views passed"
