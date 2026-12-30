#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER, TEMPLATE_PREFIX (a disposable stock
# installation) and PREFIX (fresh). Only schema definitions are copied.
# DISPOSABLE_TEST=yes ruby test/ops/native_mail_folders.rb phpbb33
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/phpbb_mail"
require_relative "../../lib/board_move/mybb_mail_folders"

engine = ARGV.fetch(0)
abort "Choose a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33 mybb18].include?(engine)
prefix, template = ENV.fetch("PREFIX"), ENV.fetch("TEMPLATE_PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use a fresh prefix and a local socket" unless [prefix, template].all? { |s| /\A[A-Za-z0-9_]{1,34}\z/.match?(s) } &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
abort "Use a fresh prefix" unless db.table_names.empty?
php = engine.start_with?("phpbb")
tables = php ? %w[users config privmsgs_to privmsgs_folder] : %w[users privatemessages]
tables.each do |table|
  db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
  db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
end
db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
db = BoardTransfer::Database.new(connection, prefix)

def check(condition, message)
  raise message unless condition
end

db.snapshot(write: true) do
  users = BoardMove::NativeAccounts.new(db, engine, "feedf00dcafe")
  4.times { |id| users.add("id" => id + 1, "name" => "FolderTest#{id}", "time" => 1) }
  owner, other, excluded, corrupt = users.ids.values
  issues = []
  report = ->(*args) { issues << args }
  adapter = php ? BoardMove::PhpbbMail.new(db, engine) : BoardMove::MybbMailFolders.new(db)
  read = ->(*ids) { adapter.each_folder(members: ids.to_set, issue: report).to_a.sort }
  install = ->(id, name) { adapter.install_folder(member: id, name: name, issue: report) }
  reject = lambda do |id, name|
    before = issues.size
    check(install.call(id, name) == false && issues.size > before, "Unsafe installation was not reported")
    check(issues.last.first(2) == ["mail_folder", id], "Wrong issue attribution")
  end
  filed = "Résumé & <old>"
  empty = %q{New 'café' "&#91;"}
  long = "N" * 31
  if php
    db.insert("config", config_name: "pm_max_boxes", config_value: "4")
    db.insert("privmsgs_folder", folder_id: 1, user_id: owner, folder_name: "Résumé &amp; &lt;old&gt;", pm_count: 1)
    db.insert("privmsgs_folder", folder_id: 2, user_id: owner, folder_name: long, pm_count: 0)
    db.insert("privmsgs_to", msg_id: 1, user_id: owner, author_id: other, folder_id: 1)
    db.insert("privmsgs_to", msg_id: 2, user_id: owner, author_id: other, folder_id: 3)
    db.update("users", "user_id", owner, user_full_folder: 4)
    copies = -> { db.query("SELECT * FROM {prefix}privmsgs_to ORDER BY msg_id").rows }
  else
    basic = BoardMove::MybbMailFolders::DEFAULT
    db.update("users", "uid", owner, pmfolders: "#{basic}$%%$5**Résumé &amp; &lt;old&gt;$%%$6**#{long}")
    [5, 7].each { |id| db.insert("privatemessages", uid: owner, folder: id, fromid: other, recipients: "", message: "private") }
    copies = -> { db.query("SELECT * FROM {prefix}privatemessages ORDER BY pmid").rows }
  end
  original = copies.call
  check(read.call(owner) == [[owner, filed], [owner, long]].sort, "Filed and long custom folders missing")
  [filed, long, empty, empty, "Inbox"].each { |name| check(install.call(owner, name) == true, "Missing exact match or creation") }
  check(install.call(other, empty) && install.call(excluded, "Excluded"), "Names were shared across owners")
  expected = [[owner, filed], [owner, long], [owner, empty], [owner, "Inbox"], [other, empty]].sort
  check(read.call(owner, other) == expected && issues.empty?, "Excluded or duplicate private folders, or character conversion loss")
  if php
    folders = db.query("SELECT folder_id,pm_count FROM {prefix}privmsgs_folder WHERE user_id=#{owner} ORDER BY folder_id").rows
    check(folders.first == [1, 1] && folders.last(2).all? { |id, count| id > 4 && count.zero? }, "Stale account linkage or changed pm_count")
    reject.call(owner, "Over quota")
    values = ["Double &amp; name", "Double &#38; name", "Bad&#10;Name", "Raw<tag>", "Bad&#1114112;"]
    values.each { |name| db.insert("privmsgs_folder", user_id: corrupt, folder_name: name, pm_count: 0) }
    # A duplicate split across read pages must still suppress both names.
    248.times { |i| db.insert("privmsgs_folder", user_id: corrupt, folder_name: "Extra #{i}", pm_count: 0) }
    db.insert("privmsgs_folder", user_id: corrupt, folder_name: "Extra 0", pm_count: 0)
    db.insert("privmsgs_folder", user_id: 900, folder_name: "Orphan", pm_count: 0)
    check(read.call(corrupt, 900) == (1..247).map { |i| [corrupt, "Extra #{i}"] }.sort, "Ambiguous, missing owner or malformed folder accepted")
  else
    native = db.query("SELECT pmfolders FROM {prefix}users WHERE uid=#{owner}").rows.first.first
    check(!native.include?("$%%$7**") && native.include?("$%%$8**"), "Orphaned mail reconnected")
    db.update("users", "uid", corrupt, pmfolders: "#{basic}$%%$5**Double &amp; name$%%$6**Double &#38; name$%%$7**Bad&#10;Name$%%$8**Raw<tag>")
    check(read.call(corrupt).empty?, "Malformed MyBB labels exported")
    reject.call(owner, "Bad$%%$Label")
  end
  check(issues.any? { |kind, id, _| kind == "mail_folder" && id == corrupt }, "Malformed folder omission not reported")
  reject.call(corrupt, "Double & name")
  reject.call(900, "Unknown owner")
  reject.call(other, "X" * 31)
  reject.call(other, "Unsafe\nname")
  reject.call(other, " bad ")
  if !php
    db.update("users", "uid", corrupt, pmfolders: "#{basic}$%%$5**One$%%$5**Two")
    check(read.call(corrupt).empty?, "Duplicate MyBB native IDs accepted")
    reject.call(corrupt, "One")
    db.update("users", "uid", corrupt, pmfolders: basic.sub("1**", "1**Renamed") + "$%%$5**Renamed")
    check(read.call(corrupt).empty?, "Renamed reserved folder exported")
    reject.call(corrupt, "Renamed")
  end
  count = issues.size
  check(copies.call == original && read.call(owner, other) == expected, "Existing mail or folder state changed")
  check(issues.size == count, "An excluded owner's warning reached the selected subset")
  check(issues.none? { |_, _, reason| reason.include?("Double") || reason.include?("Renamed") }, "Private text leaked into report")
end
check(db.query("SELECT COUNT(*) FROM {prefix}users").rows == [[0]], "Rollback failed")

# Tighten storage on the disposable tables only. A refusal must be explicit,
# without a partially appended entry or a lossy substitute.
if php
  db.query("ALTER TABLE {prefix}privmsgs_folder MODIFY folder_name VARCHAR(10) CHARACTER SET utf8mb3 NOT NULL")
else
  db.query("ALTER TABLE {prefix}users MODIFY pmfolders VARCHAR(42) CHARACTER SET utf8mb3 NOT NULL")
end
db.snapshot(write: true) do
  member = BoardMove::NativeAccounts.new(db, engine, "feedf00dcafe").add("id" => 1, "name" => "FolderTest", "time" => 1)
  adapter = php ? BoardMove::PhpbbMail.new(db, engine) : BoardMove::MybbMailFolders.new(db)
  issues = []
  report = ->(*args) { issues << args }
  ["😀", "A very long folder name"].each do |name|
    check(adapter.install_folder(member: member, name: name, issue: report) == false, "Storage check missed")
  end
  check(adapter.install_folder(member: member, name: "ok", issue: report), "Small valid name refused")
  check(issues.size == 2 && adapter.each_folder(members: Set[member], issue: report).to_a == [[member, "ok"]], "Storage loss")
end
puts "#{engine}: empty, filed, duplicate, excluded and stale folders plus storage limits verified"
connection.close
