#!/usr/bin/env ruby
# Run after test/ops/forum_move.rb with CHECK_SITE_SETTINGS=yes,
# RESTORE_SITE_SETTINGS=yes and CHECK_HISTORY=yes on synthetic fixtures.
# Export DB_SOCKET, DB_NAME, DB_USER, PREFIX and HISTORY_KEY_FILE.
#   DISPOSABLE_TEST=yes ruby test/ops/site_settings_recovery.rb phpbb33
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_history_store"
require_relative "../../lib/board_move/native_site_settings"

abort "Choose a disposable forum_move fixture" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated prefix and a local socket" unless /\A[A-Za-z0-9_]{1,34}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
key = BoardMove::HistoryCipher.load!(ENV.fetch("HISTORY_KEY_FILE"))
db = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless db.query("SELECT @@skip_networking").rows == [[1]]
conn = BoardTransfer::Database.new(db, prefix)

class SiteRows
  attr_reader :result

  def add(kind, fields:, engine:)
    raise "Unexpected or repeated settings" unless kind == "site_settings" && !@result
    @result = [engine, fields]
  end
end

fixed = %w[phpbb30 mybb18].include?(engine)
smf = engine.start_with?("smf")
clock = fixed ? { "offset" => 345, "dst" => 0 } : { "zone" => "Europe/Madrid", "zone_label" => "Madrid" }
original = { "name" => "Darkroom & Café", "tagline" => "Old glass & prints",
  "announcement" => "Print exchange on Saturday.", "topics_per_page" => 34, "posts_per_page" => 18 }.merge(clock)
native = original.except("zone_label")
if smf
  table, name, value = %w[settings variable value]
  posts, timezone = %w[defaultMaxMessages default_timezone]
  native.delete("name")
  expected = { "defaultMaxTopics" => "34", posts => "18", timezone => "Europe/Madrid",
    "news" => original.fetch("announcement") }
  expected["time_offset"] = "0" if engine == "smf20"
  expected["site_slogan"] = "Old glass &amp; prints"
  conn.require_transactional!(%w[settings themes])
elsif engine == "mybb18"
  table, name, value = %w[settings name value]
  posts, timezone, dst = %w[postsperpage timezoneoffset dstcorrection]
  native = native.except("tagline", "announcement")
  expected = { "bbname" => "Darkroom & Café", "threadsperpage" => "34", posts => "18", timezone => "+5.75", dst => "0" }
  conn.require_transactional!([table])
else
  table, name, value = %w[config config_name config_value]
  posts, timezone, dst = %w[posts_per_page board_timezone board_dst]
  native.delete("announcement")
  expected = { "sitename" => "Darkroom &amp; Café", "site_desc" => "Old glass &amp; prints",
    "topics_per_page" => "34", posts => "18", timezone => fixed ? "5.75" : "Europe/Madrid" }
  expected[dst] = "0" if fixed
  conn.require_transactional!([table])
end

# These are independent raw storage assertions. A sealed fallback must
# never mask a missing native write, an entity error or a stale page size.
keys = expected.keys.reject { |field| field == "site_slogan" }.map { |field| "'#{field}'" }.join(",")
physical = lambda do
  rows = conn.query("SELECT #{name},#{value} FROM {prefix}#{table} WHERE BINARY #{name} IN (#{keys})").rows
  if smf
    rows += conn.query(<<~SQL).rows
      SELECT variable,value FROM {prefix}themes
      WHERE id_theme=1 AND id_member=0 AND variable='site_slogan'
    SQL
  end
  raise "Repeated native setting" unless rows.to_h.size == rows.size
  rows.to_h
end
saved = nil
conn.snapshot do
  BoardMove::NativeHistoryStore.new(conn, engine, key).read do |row|
    next unless row.fetch("kind") == "site_settings"
    raise "Ambiguous protected settings" unless row.fetch("engine") == engine && !saved
    saved = row.fetch("data")
  end
end
abort "Expected the seeded forum_move settings" unless saved && JSON.parse(saved.fetch("original")) ==
  { "type" => "site_settings", "fields" => original, "engine" => "rubyboard" }
actual = physical.call
raise "Unexpected native values for #{expected.keys.select { |field| actual[field] != expected[field] }.join(", ")}" unless actual == expected
raise "Wrong protected read-back" unless JSON.parse(saved.fetch("written")) == native

export = lambda do |archive|
  rows, issues = SiteRows.new, []
  BoardMove::NativeSiteSettings.new(conn, engine, issue: ->(*args) { issues << args }).export(rows, saved: archive)
  [rows.result, issues]
end
# SMF's stock name is in Settings.php. The database-only synthetic fixture
# deliberately provides no configuration file, so review must be explicit
# even when the sealed companion preserves the original public name.
expected_issues = smf ? [["site_settings", 0, "Literal SMF forum name unavailable in Settings.php; review manually"]] : []
baseline = [["rubyboard", original], expected_issues]
raise "Unexpected direct export" unless export.call(nil) == [[engine, native], expected_issues]
raise "Protected settings lost" unless export.call(saved) == baseline

clock_edit = fixed ? { timezone => "-3.5", dst => "1" } : { timezone => "UTC" }
new_clock = fixed ? { "offset" => -210, "dst" => 1 } : { "zone" => "UTC" }
edits = [
  [{ posts => "27" }, original.merge("posts_per_page" => 27)],
  [clock_edit, original.except(*BoardMove::SiteSettingsRecord::CLOCK).merge(new_clock)]
]
edits.each do |changes, target|
  conn.snapshot(write: true) do
    raise "Fixture changed" unless physical.call == expected
    changes.each do |field, new_value|
      result = conn.query("UPDATE {prefix}#{table} SET #{value}='#{new_value}' WHERE BINARY #{name}='#{field}'")
      raise "Expected exactly one native change" unless result.affected_rows == 1
    end
    raise "Unexpected setting changed" unless physical.call == expected.merge(changes)
    record, issues = export.call(saved)
    raise "Owner edit lost or unrelated fallback changed" unless record == ["rubyboard", target]
    expected_edit_issues = expected_issues + [["site_settings", 0, "Native board settings changed. Current values take precedence for the edited fields"]]
    raise "Missing or unexpected review warning" unless issues == expected_edit_issues
  end
  raise "Native rollback failed" unless physical.call == expected && export.call(saved) == baseline
end
db.close
puts "#{engine}: stored settings, direct and protected exports, owner page and clock edits, warnings and rollback passed"
