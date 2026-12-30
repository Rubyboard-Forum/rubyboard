#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME, DB_USER and PREFIX for fresh synthetic tables.
# PHPBB_STOCK is a trusted unpacked phpBB tree for this profile.
#   DISPOSABLE_TEST=yes ruby test/ops/phpbb_site_settings.rb phpbb33
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_site_settings"
require_relative "../../lib/board_move/site_settings_record"

engine = ARGV.fetch(0)
abort "Choose a disposable phpBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use an unused prefix and a local socket" unless /\A[A-Za-z0-9_]{1,34}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, prefix)
abort "Use a fresh prefix" unless db.table_names.empty?
stock = ENV.fetch("PHPBB_STOCK")
data = File.read(File.join(stock, "install/schemas/schema_data.sql"))
acp = File.read(File.join(stock, "includes/acp/acp_board.php"))
header = File.read(File.join(stock, "styles/prosilver/template/overall_header.html"))
raise "Unsupported template" unless header.include?("{SITENAME}") && header.include?("{SITE_DESCRIPTION}")
legacy = engine == "phpbb30"
settings = { "sitename" => "R&amp;B &quot;Club&quot;", "site_desc" => "Maps &amp;amp; cafés",
  "topics_per_page" => "25", "posts_per_page" => "10", "board_timezone" => legacy ? "5.75" : "Europe/Madrid" }
settings["board_dst"] = "1" if legacy
settings.each_key do |name|
  raise "Unexpected stock configuration" unless data.include?("'#{name}'") && acp.include?("'#{name}'")
end
db.query(<<~SQL)
  CREATE TABLE {prefix}config (
    config_name VARCHAR(255) PRIMARY KEY, config_value VARCHAR(255) NOT NULL,
    is_dynamic TINYINT UNSIGNED NOT NULL DEFAULT 0
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_bin
SQL
settings.merge("board_email" => "secret", "pass" => "secret", "board_disable_msg" => "secret").each do |name, value|
  db.insert("config", config_name: name, config_value: value)
end
issues = []
issue = lambda do |kind, id, reason|
  raise "Unsafe issue" unless kind == "site_settings" && id.zero? && !reason.match?(/secret|Madrid|Club|<|&/)
  issues << reason
end
adapter = BoardMove::PhpbbSiteSettings.new(db, engine)
read = -> { adapter.read(issue: issue) }
write = ->(fields) { adapter.write(fields: fields, issue: issue) }
raw = -> { db.query("SELECT config_name,config_value FROM {prefix}config ORDER BY config_name").rows.to_h }
original = raw.call
expected = { "name" => 'R&B "Club"', "tagline" => "Maps &amp; cafés", "topics_per_page" => 25, "posts_per_page" => 10 }
expected.merge!(legacy ? { "offset" => 345, "dst" => 1 } : { "zone" => "Europe/Madrid" })
raise "Wrong source fields" unless read.call == expected && issues.empty?
BoardMove::SiteSettingsRecord.validate_fields!(expected)
begin
  write.call("name" => "Outside transaction")
  raise "Write without transaction succeeded"
rescue BoardTransfer::Invalid
  raise unless raw.call == original
end
updated = { "name" => "Robin's \"Jazz\" & Soul", "tagline" => "", "posts_per_page" => 50, "topics_per_page" => 1 }
updated["name"] += " 🎺" if engine == "phpbb33"
updated.merge!(legacy ? { "offset" => -210, "dst" => 0 } : { "zone" => "America/St_Johns" })
db.snapshot(write: true) do
  write.call(updated.merge("board_email" => "new"))
  encoded = raw.call
  raise "Unexpected escaping" unless encoded["sitename"] == "Robin's &quot;Jazz&quot; &amp; Soul" + (engine == "phpbb33" ? " &#127930;" : "")
  raise "Profile fields changed" unless encoded.except(*settings.keys) == original.except(*settings.keys)
  raise "Re-read failed" unless read.call == updated && issues.empty?
end
raise "Preview did not roll back" unless raw.call == original && read.call == expected
db.snapshot(write: true) do
  write.call("name" => "x" + "&" * 100, "tagline" => "<em>Unsafe</em>", "posts_per_page" => "10",
    "topics_per_page" => 0, "announcement" => "Secret", "zone" => "Zone/Missing")
  raise "Unrepresentable values written" unless raw.call == original && issues.size == 6
  issues.clear
  write.call("offset" => 345, "dst" => 0)
  raise "Fixed offset failed" unless read.call.slice("offset", "dst") == { "offset" => 345, "dst" => 0 }
  write.call("zone" => "UTC")
  raise "UTC missing" unless read.call.slice("zone", "offset", "dst") == (legacy ? { "offset" => 0, "dst" => 0 } : { "zone" => "UTC" })
end
read.call
db.snapshot(write: true) do
  db.query("UPDATE {prefix}config SET config_value='changed' WHERE config_name IN ('sitename','board_timezone')")
  db.query("UPDATE {prefix}config SET is_dynamic=1 WHERE config_name='site_desc'")
  db.query("DELETE FROM {prefix}config WHERE config_name='posts_per_page'")
  before = raw.call
  write.call(updated.except("topics_per_page"))
  raise "Stale configuration changed" unless raw.call == before && issues.size == 4
  issues.clear
  db.query("UPDATE {prefix}config SET config_value='&lt;img&gt;' WHERE config_name='sitename'")
  raise "Unsafe or missing fields exposed" unless read.call == { "topics_per_page" => 25 } && issues.size == 4
  ["&#xD800;", "&#x110000;", "A &copy; B", "[b]Hello[/b]", 'raw "quotes"'].each do |unsafe|
    db.query("UPDATE {prefix}config SET config_value='#{unsafe}' WHERE config_name='sitename'")
    raise "Invalid text returned" if read.call.key?("name")
  end
end
issues.clear
read.call
db.snapshot(write: true, commit: true) { write.call(updated) }
raise "Committed profile mismatch" unless read.call == updated && issues.empty?
puts "#{engine}: public configuration, entities, native clocks, row guards, rollback and commit passed"
