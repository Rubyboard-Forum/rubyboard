#!/usr/bin/env ruby
# Set DB_SOCKET, DB_NAME and DB_USER for a stopped, disposable lab.
# TEMPLATE_PREFIX is an installed schema. Only table definitions are copied.
# DISPOSABLE_TEST=yes TEMPLATE_PREFIX=phpbb_ ruby test/ops/post_subjects.rb phpbb33
require "securerandom"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"

def fixture(directory, topics)
  file = File.join(directory, SecureRandom.hex(6))
  BoardTransfer.new_file(file) do |out|
    writer = BoardTransfer::Writer.new(out, "rubyboard")
    writer.add("forum", id: 8, name: "Club")
    id = 0
    topics.each_with_index do |(title, subjects), n|
      writer.add("topic", id: n + 1, title: title, locked: false, pinned: false)
      subjects.each do |subject|
        id += 1
        writer.add("post", id: id, author: 0, name: "Visitor", body: "Post #{id}",
          time: 1_700_000_000 + id, **{ subject: subject }.compact)
      end
    end
    writer.finish
  end
  file
end

def rejected(message)
  yield
  raise "Expected rejection"
rescue BoardTransfer::Invalid => error
  raise unless message.match?(error.message)
end

def check(db, engine, directory)
  smf = engine.start_with?("smf")
  mybb = engine == "mybb18"
  forum = if smf
    db.insert("boards", id_cat: 1, name: "Club", description: "", member_groups: "")
  elsif mybb
    db.insert("forums", name: "Club", type: "f", linkto: "", description: "", parentlist: "", rules: "",
      password: "", allowhtml: 0, allowmycode: 0)
  else
    db.insert("forums", forum_type: 1, forum_name: "Club", forum_desc: "", forum_parents: "", forum_rules: "")
  end
  target = BoardTransfer::Target.new(db, engine, { 8 => forum })
  source = BoardTransfer::Source.new(db, engine)
  if smf
    rejected(/SMF uses the first subject/) do
      target.write(fixture(directory, { "Topic" => [nil], "Another" => [""] }))
    end
  end
  # Include a trailing space. Strict SQL modes alone can still truncate it.
  too_long = mybb ? "z" * 120 + " " : "&" * 51 + " "
  rejected(/subject for post 2/) { target.write(fixture(directory, { "Topic" => [nil, too_long] })) }
  rejected(/subject for topic 1|subject for post 1/) { target.write(fixture(directory, { too_long => [nil] })) }

  opening = smf ? nil : "Opening subject"
  title = "Café & club"
  final = %q{Re: "It's <blue>" &amp; 雨}
  # Include an exact-width multibyte subject, and cross an SQL page with
  # both an inherited subject and one that differs only in case.
  subjects = [nil, "é" * (mybb ? 120 : 255), "  ", "Plain", "Re: #{title}"]
  subjects << "Launch 🚀" unless mybb
  subjects.fill(nil, subjects.size...249)
  subjects.concat([title.downcase, title, final])
  input = fixture(directory, { "Other topic" => [opening, ""], title => subjects })
  target.write(input)
  table, column, pk = smf ? %w[messages subject id_msg] : mybb ? %w[posts subject pid] : %w[posts post_subject post_id]
  raise "Trial retained posts" unless db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows == [[0]]
  target.write(input, apply: target.approval)
  expected = mybb ? final : "Re: &quot;It's &lt;blue&gt;&quot; &amp;amp; 雨"
  latest = db.query("SELECT #{column} FROM {prefix}#{table} ORDER BY #{pk} DESC LIMIT 1").rows
  raise "Incorrect native encoding" unless latest == [[expected]]
  if mybb
    raise "MyBB must cache thread title" unless db.query("SELECT lastpostsubject FROM {prefix}forums").rows == [[title]]
  elsif !smf
    topic_cache = db.query("SELECT topic_last_post_subject FROM {prefix}topics ORDER BY topic_id").rows
    forum_cache = db.query("SELECT forum_last_post_subject FROM {prefix}forums").rows
    raise "Wrong phpBB topic subjects" unless topic_cache == [[""], [expected]]
    raise "Wrong phpBB forum subject" unless forum_cache == [[expected]]
  end

  output = File.join(directory, "read.jsonl")
  source.read(output)
  actual = []
  BoardTransfer::Reader.new(output).each { |row| actual << row.except("id") unless row["type"] == "forum" }
  wanted = []
  current = nil
  BoardTransfer::Reader.new(input).each do |row|
    current = row.fetch("title") if row["type"] == "topic"
    row.delete("subject") if row["subject"] == current
    wanted << row.except("id") unless row["type"] == "forum"
  end
  raise "Lost or added post subjects" unless actual == wanted
  db.query("UPDATE {prefix}#{table} SET #{column}=CONCAT('Bad',CHAR(10),'line') WHERE #{pk}>0 ORDER BY #{pk} DESC LIMIT 1")
  rejected(/Invalid subject on post/) { source.read(File.join(directory, "invalid.jsonl")) }
end

engine = ARGV.fetch(0)
abort "Choose a disposable test" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  %w[phpbb30 phpbb31 phpbb32 phpbb33 smf20 smf21 mybb18].include?(engine)
socket, template = ENV.fetch("DB_SOCKET"), ENV.fetch("TEMPLATE_PREFIX")
abort "Use a local socket and template prefix" unless socket.start_with?("/") && File.socket?(socket) &&
  /\A[a-zA-Z0-9_]{1,32}\z/.match?(template)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, "subj#{SecureRandom.hex(8)}_")
abort "Prefix already used" unless db.table_names.empty?
tables = case engine
when "mybb18" then %w[forums threads posts users]
when "smf20", "smf21" then %w[boards topics messages members]
else %w[forums topics posts users]
end
created = []
begin
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  Dir.mktmpdir("post-subjects-") { |directory| check(BoardTransfer::Database.new(connection, db.identity.last), engine, directory) }
  puts "#{engine} passed native subject export, rollback, storage limits, last-post displays and read-back"
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
