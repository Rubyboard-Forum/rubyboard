#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX for fresh synthetic tables.
# MYBB_STOCK is an unpacked, trusted MyBB 1.8 tree.
#   DISPOSABLE_TEST=yes ruby test/ops/mybb_site_settings.rb mybb18
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/mybb_site_settings"
require_relative "../../lib/board_move/site_settings_record"

abort "Choose a disposable MyBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use an unused prefix and a local socket" unless /\A[A-Za-z0-9_]{1,34}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
abort "Use a fresh prefix" unless db.table_names.empty?
stock = File.join(ENV.fetch("MYBB_STOCK"), "install/resources")
ddl = File.read(File.join(stock, "mysql_db_tables.php"))[/CREATE TABLE mybb_settings \(.*?\n\) ENGINE=MyISAM/m]
db.query(ddl.sub("mybb_settings", "{prefix}settings"))
xml = File.read(File.join(stock, "settings.xml"))
template = File.read(File.join(stock, "mybb_theme.xml"))
raise "Unexpected MyBB title context" unless template.include?(%q|title="{$mybb->settings['bbname']}"|)
settings = { "bbname" => "Signals &amp; cafés", "threadsperpage" => "25", "postsperpage" => "10",
  "timezoneoffset" => "+8.5", "dstcorrection" => "1" }
settings.each_key { |name| raise "Unknown setting" unless xml.include?(%Q(<setting name="#{name}">)) }
def add(db, key, value)
  db.insert("settings", name: key, value: value, description: "", optionscode: "", isdefault: 1)
end
settings.merge("homename" => "secret", "bburl" => "secret", "smtp_pass" => "secret").each { |name, value| add(db, name, value) }
issues = []
issue = lambda do |kind, id, reason|
  raise "Unsafe issue" unless kind == "site_settings" && id.zero? && !reason.match?(/secret|Signals|<|&/)
  issues << reason
end
adapter = BoardMove::MybbSiteSettings.new(db, "mybb18")
read = -> { adapter.read(issue: issue) }
write = ->(fields) { adapter.write(fields: fields, issue: issue) }
raw = -> { db.query("SELECT sid,name,value FROM {prefix}settings ORDER BY sid").rows }
original = raw.call
expected = { "name" => "Signals & cafés", "topics_per_page" => 25, "posts_per_page" => 10, "offset" => 510, "dst" => 1 }
raise "Wrong source fields" unless read.call == expected && issues.empty?
BoardMove::SiteSettingsRecord.validate_fields!(expected)
begin
  db.snapshot(write: true) { write.call("name" => "No transaction") }
  raise "Unsafe engine accepted"
rescue BoardTransfer::Invalid
  raise unless raw.call == original
end
db.query("ALTER TABLE {prefix}settings ENGINE=InnoDB")
begin
  write.call("name" => "Outside transaction")
  raise "Write without transaction succeeded"
rescue BoardTransfer::Invalid
  raise unless raw.call == original
end
updated = { "name" => "Robin's Jazz & Soul", "topics_per_page" => 99, "posts_per_page" => 7, "offset" => 345, "dst" => 0 }
db.snapshot(write: true) do
  write.call(updated.merge("bburl" => "unrelated"))
  raise "Unexpected settings" unless raw.call.map(&:last) == ["Robin's Jazz & Soul", "99", "7", "+5.75", "0", "secret", "secret", "secret"]
  raise "Re-read failed" unless read.call == updated && issues.empty?
end
raise "Preview did not roll back" unless raw.call == original && read.call == expected
db.snapshot(write: true) do
  write.call("name" => 'unsafe "name"', "tagline" => "Private", "announcement" => "Hidden", "zone" => "Europe/Madrid",
    "topics_per_page" => 10_000, "posts_per_page" => -1)
  raise "Unsupported fields applied" unless issues.size == 6 && raw.call == original
  ["&lt;b&gt;Unsafe", "&#xDFFF;", "R&amp;D", "A &copy; B", "Two\nLines", "Unsafe\\Name"].each do |input|
    write.call("name" => input)
    raise "Ambiguous name changed" unless raw.call == original
  end
  issues.clear
  add(db, "bbname", "Duplicate")
  db.query("UPDATE {prefix}settings SET isdefault=0 WHERE name='threadsperpage'")
  db.query("UPDATE {prefix}settings SET value='0' WHERE name='postsperpage'")
  db.query("DELETE FROM {prefix}settings WHERE name='dstcorrection'")
  before = raw.call
  write.call(updated)
  raise "Duplicate, stale or missing setting" unless before == raw.call && issues.size == 4
  raise "Unexpected default" unless read.call == { "posts_per_page" => 20 }
end
issues.clear
read.call
hours = xml[/<setting name="timezoneoffset">.*?<\/setting>/m].scan(/option value=\\"([+0-9.-]+)\\"/).flatten
raise "Unexpected timezone count" unless hours.size == 41
db.snapshot(write: true) do
  hours.each do |hour|
    offset = (Rational(hour) * 60).to_i
    write.call("offset" => offset, "dst" => 0)
    raise "Wrong selector" unless read.call["offset"] == offset && raw.call[3].last == hour
  end
end
read.call
db.snapshot(write: true, commit: true) { write.call(updated) }
raise "Committed profile mismatch" unless read.call == updated && issues.empty?
puts "mybb18: settings XML, all guest offsets, private fields, duplicates, rollback and commit passed"
