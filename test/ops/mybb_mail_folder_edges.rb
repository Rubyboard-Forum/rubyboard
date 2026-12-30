#!/usr/bin/env ruby
# Direct adapter tests on unused synthetic prefixes. The PM table shape can be
# cloned from an independently installed MyBB 1.8 schema without any data.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/mybb_mail"

abort "Use DISPOSABLE_TEST=yes and mybb18" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
base = ENV.fetch("PREFIX")
abort "Use a dedicated unused prefix" unless /\A[a-zA-Z0-9_]{1,24}\z/.match?(base)
template = ENV["MYBB_FOLDER_TEMPLATE_PREFIX"]
abort "Invalid native template prefix" if template && !/\A[a-zA-Z0-9_]{1,40}\z/.match?(template)
connection = Trilogy.new(socket:ENV.fetch("DB_SOCKET"),database:ENV.fetch("DB_NAME"),username:ENV.fetch("DB_USER"),
  password:(File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]),encoding:"utf8mb4")
BASIC = BoardMove::MybbMailFolders::DEFAULT
CODEC = BoardMove::MybbMailFolders


def assert(condition,message)
  raise message unless condition
end

def create_fixture(connection,prefix,template,users_shape,engine="InnoDB")
  db=BoardTransfer::Database.new(connection,prefix)
  abort "Fixture prefix already exists" unless db.table_names.empty?
  db.query("CREATE TABLE {prefix}users (uid INT UNSIGNED PRIMARY KEY#{users_shape}) ENGINE=#{engine}")
  if template
    db.query("CREATE TABLE {prefix}privatemessages LIKE #{template}privatemessages")
    db.query("ALTER TABLE {prefix}privatemessages ENGINE=InnoDB")
  else
    db.query(<<~SQL)
      CREATE TABLE {prefix}privatemessages (pmid INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,uid INT UNSIGNED NOT NULL,
        toid INT UNSIGNED NOT NULL,fromid INT UNSIGNED NOT NULL,recipients TEXT NOT NULL,folder SMALLINT UNSIGNED NOT NULL,
        subject VARCHAR(120) NOT NULL,message TEXT NOT NULL,dateline INT UNSIGNED NOT NULL,status TINYINT NOT NULL,
        smilieoff TINYINT DEFAULT 0,includesig TINYINT DEFAULT 0,receipt TINYINT DEFAULT 0,statustime INT UNSIGNED DEFAULT 0)
        ENGINE=InnoDB DEFAULT CHARACTER SET=utf8mb4
    SQL
  end
  BoardTransfer::Database.new(connection,prefix)
end

def row(id,owner,label,sender:1,sent:false)
  { "id"=>id,"sender"=>sender,"sent"=>sent,"time"=>Time.now.to_i-60,"body"=>"Synthetic edge #{id}",
    "recipients"=>[{ "member"=>owner,"blind"=>false,"kept"=>true,"read"=>false,"labels"=>[label],"inbox"=>false }] }
end

def write(db,adapter,row,issue)
  db.snapshot(write:true,commit:true) { adapter.write(row,subject:"Edge #{row.fetch('id')}",issue:issue) }
end

def placement(db,id)
  db.query("SELECT folder FROM {prefix}privatemessages WHERE subject='Edge #{Integer(id)}' AND uid<>0 ORDER BY pmid DESC LIMIT 1").rows.dig(0,0)
end

def raw(db,owner)
  db.query("SELECT pmfolders FROM {prefix}users WHERE uid=#{Integer(owner)}").rows.dig(0,0)
end

def read(db,issue)
  rows=[]
  db.snapshot do
    BoardMove::MybbMail.new(db,"mybb18").read(members:Set[1,2,3],decode:->(value){value},plain:->(value,_){value},issue:issue) { |row| rows<<row }
  end
  rows
end

notes=[]
issue=->(kind,id,reason) { notes << [kind,id,reason] }
main=create_fixture(connection,"#{base}main_",template,",pmfolders TEXT CHARACTER SET utf8mb4 NOT NULL")
full=BASIC.dup
index=100
loop do
  label="#{index}-" + ("x" * (99-index.to_s.length))
  appended="#{full}$%%$#{index}**#{label}"
  break if appended.bytesize > 65_535
  full=appended
  index+=1
end
main.insert("users",uid:1,pmfolders:full)
main.insert("users",uid:2,pmfolders:BASIC+'$%%$5**Repeated$%%$6**Repeated')
main.insert("users",uid:3,pmfolders:BASIC+'$%%$65535**Last assigned')
main.insert("privatemessages",uid:3,fromid:1,toid:3,folder:5,status:1,subject:"Unknown existing folder",message:"Old retained row",dateline:Time.now.to_i-60,recipients:BoardMove::MybbMail::AddressList.dump([3],[]))
adapter=BoardMove::MybbMail.new(main,"mybb18")
assert(write(main,adapter,row(1,1,"😀"*100,sender:2),issue),"Capacity fallback dropped a retained copy")
assert(placement(main,1)==1 && raw(main,1)==full,"Native TEXT overflow changed or truncated the owner map")
assert(write(main,adapter,row(2,2,"Repeated"),issue) && placement(main,2)==1,"Duplicate destination label selected silently")
assert(write(main,adapter,row(3,3,"Available ID"),issue) && placement(main,3)==6,"Existing orphan folder ID reused or exhausted unnecessarily")
assert(write(main,adapter,row(4,3,"Available ID"),issue) && placement(main,4)==6,"Matching folder label not reused")
wide="é"*100
assert(write(main,adapter,row(5,3,wide),issue) && placement(main,5)==7,"Valid 100-character Unicode label lost")
assert(write(main,adapter,row(6,3,"x"*101),issue) && placement(main,6)==1,"Oversized label was truncated or activated")
source=read(main,issue).find { |entry| entry["subject"]=="Edge 5" }
assert(source.fetch("recipients").first.fetch("labels")==[wide],"Wide label changed on read")
assert(notes.any? { |_,id,reason| id==1 && reason.include?("exceeds native") } && notes.any? { |_,id,reason| id==2 && reason.include?("ambiguous") } && notes.any? { |_,id,reason| id==6 && reason.include?("unrepresentable") },"Missing capacity or ambiguity review issues")

latin=create_fixture(connection,"#{base}latin_",template,",pmfolders TEXT CHARACTER SET latin1 NOT NULL")
[1,2].each { |id| latin.insert("users",uid:id,pmfolders:BASIC) }
adapter=BoardMove::MybbMail.new(latin,"mybb18")
assert(write(latin,adapter,row(7,2,"Festival 🎈"),issue) && placement(latin,7)==1 && raw(latin,2)==BASIC,"Unrepresentable charset label changed native data")
assert(write(latin,adapter,row(8,2,"Café & notes"),issue) && placement(latin,8)==5,"Representable Latin1 label declined")
source=read(latin,issue).find { |entry| entry["subject"]=="Edge 8" }
assert(source.fetch("recipients").first.fetch("labels")==["Café & notes"],"Latin1 label did not return as Unicode")

missing=create_fixture(connection,"#{base}missing_",template,"")
[1,2].each { |id| missing.insert("users",uid:id) }
adapter=BoardMove::MybbMail.new(missing,"mybb18")
assert(write(missing,adapter,row(9,2,"Archive"),issue) && placement(missing,9)==1,"Partial schema did not safely fall back")
missing.query("UPDATE {prefix}privatemessages SET folder=9 WHERE subject='Edge 9'")
partial=read(missing,issue).find { |entry| entry["subject"]=="Edge 9" }
assert(partial && !partial.fetch("recipients").first.key?("labels"),"Partial schema exposed unavailable folder label")

nontrx=create_fixture(connection,"#{base}nontrx_",template,",pmfolders TEXT NOT NULL","MyISAM")
[1,2].each { |id| nontrx.insert("users",uid:id,pmfolders:BASIC) }
adapter=BoardMove::MybbMail.new(nontrx,"mybb18")
begin
  write(nontrx,adapter,row(10,2,"Archive",sent:true),issue)
  raise "Nontransactional folder table unexpectedly accepted a write"
rescue BoardTransfer::Invalid => error
  assert(error.message.include?("Need InnoDB"),"Unexpected transactional validation error")
end
assert(nontrx.query("SELECT COUNT(*) FROM {prefix}privatemessages").rows.dig(0,0).zero? && raw(nontrx,2)==BASIC,"Transactional guard allowed a partial PM or folder mutation")
connection.close
puts "mybb18: folder capacity, ID collision, charset, partial schema and transactional guard passed"
