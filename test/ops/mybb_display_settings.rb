#!/usr/bin/env ruby
# Use a private lab socket, an unused PREFIX and an unpacked, trusted MyBB
# 1.8 source tree (MYBB_STOCK). No existing tables or user files are read.
# Export DB_SOCKET, DB_NAME, DB_USER and optionally PHP_BIN, DB_PASSWORD_FILE.
#   DISPOSABLE_TEST=yes ruby test/ops/mybb_display_settings.rb mybb18
require "json"
require "open3"
require "set"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/display_record"
require_relative "../../lib/board_move/mybb_display_settings"

abort "Choose a disposable MyBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix = ENV.fetch("PREFIX")
socket = ENV.fetch("DB_SOCKET")
abort "Use a dedicated prefix and local socket" unless /\A[A-Za-z0-9_]{1,28}\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
stock = Pathname.new(ENV.fetch("MYBB_STOCK")).realpath
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a fresh prefix" unless BoardTransfer::Database.new(connection, prefix).table_names.empty?
source, target, reduced, bare = %w[src dst mini bare].map { |name| BoardTransfer::Database.new(connection, "#{prefix}#{name}_") }
ddl = stock.join("install/resources/mysql_db_tables.php").read[/CREATE TABLE mybb_users \(.*?\n\) ENGINE=MyISAM/m]
abort "Missing stock MyBB users table" unless ddl
[source, target].each { |db| db.query(ddl.sub("mybb_users", "{prefix}users").sub("MyISAM", "InnoDB")) }
reduced.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, timezone VARCHAR(3), language VARCHAR(2),
  dateformat VARCHAR(1), invisible TINYINT) ENGINE=InnoDB")
bare.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY) ENGINE=InnoDB")

def add_user(db, id, fields = {})
  db.insert("users", { uid: id, username: "Synthetic#{id}", password: "unchanged", email: "u#{id}@example.invalid",
    signature: "", buddylist: "", ignorelist: "", pmfolders: "", notepad: "", usernotes: "", usergroup: 7,
    invisible: 1, hideemail: 1, allownotices: 0, receivepms: 0, style: 4 }.merge(fields))
end

def row(db, id)
  result = db.query("SELECT * FROM {prefix}users WHERE uid=#{id}")
  result.fields.zip(result.rows.fetch(0)).to_h
end

def check_native_dates(stock, target)
  php = <<~'PHP'
    error_reporting(0);
    require $argv[1];
    $mybb = (object) [];
    $dates = [];
    foreach(json_decode(stream_get_contents(STDIN), true) as $row) {
      $mybb->user = ['uid' => 1, 'timezone' => $row[0], 'dst' => $row[1]];
      $dates[] = my_date('Y-m-d H:i', $row[2], '', false);
    }
    echo json_encode([$dates, array_keys(get_supported_timezones())]);
  PHP
  samples = [[901, 1], [902, 7], [903, 1], [903, 7], [904, 7], [1401, 1]].map do |id, month|
    row(target, id).values_at("timezone", "dst") << Time.utc(2025, month, 15, 12).to_i
  end
  out, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "allow_url_fopen=0", "-r", php,
    stock.join("inc/functions.php").to_s, stdin_data: JSON.generate(samples))
  raise "MyBB formatter failed: #{err}" unless status.success?
  dates, hours = JSON.parse(out)
  raise "Wrong native display times" unless dates == ["2025-01-15 13:00", "2025-07-15 14:00",
    "2025-01-15 09:30", "2025-07-15 09:30", "2025-07-15 17:45", "2025-01-15 12:00"]
  raise "Unrecognized MyBB time zone selector" unless hours.map(&:to_s).sort == BoardMove::MybbDisplaySettings::HOURS.sort
  init = stock.join("inc/init.php").read
  BoardMove::MybbDisplaySettings::FORMATS.each do |name, choices|
    selectors = init[/\$#{name}s = array\((.*?)\);/m, 1].scan(/=> "([^"]+)"/).flatten
    raise "Wrong #{name} selectors" unless choices.drop(1) == selectors
  end
end

issues = []
issue = lambda do |kind, id, reason|
  raise "Unsafe issue" unless kind == "display" && id.is_a?(Integer) && !reason.match?(/Secret|Madrid|espanol|english|\d/)
  issues << id
end
profile = BoardMove::MybbDisplaySettings
add_user(source, 1, timezone: "1", dst: 0, dstcorrection: 2, language: "english", dateformat: "13", timeformat: "3")
add_user(source, 2, timezone: "1", dst: 1, dstcorrection: 2, language: "english_uk", dateformat: "10", timeformat: "1")
add_user(source, 3, timezone: "-3.5", dst: 1, dstcorrection: 1, language: "spanish", timeformat: "2")
add_user(source, 4, timezone: "+5.75", language: "custom")
add_user(source, 5, timezone: "5.25", language: "../Secret", dateformat: "99", timeformat: "4")
add_user(source, 6, timezone: "1", dst: 1, dstcorrection: 0, language: "absent")
add_user(source, 501)
add_user(source, 502, language: "Secret")
profile::HOURS.each_with_index { |hours, i| add_user(source, 10 + i, timezone: hours, dateformat: (i % 14).to_s) }
Dir.mktmpdir("mybb-display-") do |tmp|
  ENV["MEDIA_ROOT"] = File.realpath(tmp)
  dir = Pathname.new(ENV["MEDIA_ROOT"]).join("inc/languages")
  %w[english english_uk spanish custom linked].each do |slug|
    dir.join(slug).mkpath
    dir.join(slug, "global.lang.php").write("fixture")
    dir.join("#{slug}.php").write("fixture") unless slug == "linked"
  end
  File.symlink(dir.join("english.php"), dir.join("linked.php"))
  reader = profile.new(source, "mybb18")
  settings = source.snapshot { reader.read(members: Set.new(1..501), issue: issue).to_h }
  settings.each_value { |fields| BoardMove::DisplayRecord.validate_fields!(fields) }
  raise "Invalid source preferences" unless issues == [5, 5, 5, 5, 6, 6] &&
    !settings.key?(5) && !settings.key?(502) && settings[6] == { "engine" => "mybb18", "language" => "absent",
      "date_format" => "", "time_format" => "" }
  raise "Missing automatic daylight" unless settings[1] == { "engine" => "mybb18", "offset" => 60, "dst" => 2,
    "dst_active" => 0, "language" => "english", "locale" => "en", "date_format" => "Y-m-d", "time_format" => "H:i" } &&
    settings[2].values_at("locale", "dst_active", "date_format") == ["en-GB", 1, "l, F jS, Y"]
  raise "Fractional offsets" unless settings[3].values_at("offset", "dst", "locale") == [-210, 1, "es-ES"] &&
    settings[4]["offset"] == 345 && !settings[4].key?("locale")
  raise "Missing inherited defaults" unless settings[501].values_at("zone", "offset", "dst", "language", "date_format", "time_format") ==
    ["UTC", 0, 0, "", "", ""]
  settings.delete(6)
  issues.clear
  writer = profile.new(target, "mybb18")
  settings.each_key { |id| add_user(target, id + 900) }
  add_user(target, 1)
  untouched = row(target, 1)
  original = row(target, 901)
  target.snapshot(write: true) { writer.write(member: 901, fields: settings[1], issue: issue) }
  raise "Preview left changes" unless original == row(target, 901)
  target.snapshot(write: true, commit: true) do
    settings.each do |id, fields|
      writer.write(member: id + 900, fields: fields.merge("avatar" => "gold", "theme" => "midnight",
        "usergroup" => 4, "invisible" => 0, "receivepms" => 1, "password" => "Secret"), issue: issue)
    end
  end
  expected = settings.transform_keys { |id| id + 900 }
  raise "Changed private settings" unless row(target, 1) == untouched &&
    original.except(*profile::COLUMNS) == row(target, 901).except(*profile::COLUMNS)
  raise "Failed native round trip" unless writer.read(members: expected.keys.to_set, issue: issue).to_h == expected && issues.empty?
  check_native_dates(stock, target)

  target.snapshot(write: true) do
    writer.write(member: 901, fields: { "engine" => "phpbb33", "language" => "en", "locale" => "en-GB" }, issue: issue)
    raise "Wrong British English pack" unless row(target, 901)["language"] == "english_uk"
    writer.write(member: 901, fields: { "engine" => "rubyboard", "locale" => "es-ES", "zone" => "UTC" }, issue: issue)
    before = row(target, 901)
    raise "Locale mapping" unless before.values_at("language", "timezone", "dst", "dstcorrection") == ["spanish", "0", 0, 0]
    writer.write(member: 901, fields: { "zone" => "Europe/Madrid", "engine" => "mybb18", "language" => "linked",
      "time_format" => "Secret", "date_format" => "Secret" }, issue: issue)
    writer.write(member: 901, fields: { "language" => "absent", "engine" => "mybb18", "offset" => 367 }, issue: issue)
    writer.write(member: 901, fields: { "offset" => 60, "dst" => 2 }, issue: issue)
    raise "Lost settings on unsupported input" unless issues == [901] * 7 && row(target, 901) == before
  end
  issues.clear
  reduced.insert("users", uid: 1, timezone: "0", dateformat: "", language: "", invisible: 1)
  mini = profile.new(reduced, "mybb18")
  reduced.snapshot(write: true) do
    mini.write(member: 1, fields: settings[1], issue: issue)
    mini.write(member: 1, fields: { "offset" => 765 }, issue: issue)
    mini.write(member: 1, fields: { "offset" => 60, "date_format" => "d.m.Y" }, issue: issue)
    raise "Reduced schema" unless issues == [1] * 5 && mini.read(members: Set[1], issue: issue).to_h[1] ==
      { "engine" => "mybb18", "offset" => 60, "dst" => 0, "date_format" => "d.m.Y", "language" => "" }
  end
  raise "Invented preferences" unless profile.new(bare, "mybb18").read(members: Set[1], issue: issue).to_a.empty?
  issues.clear
  ENV.delete("MEDIA_ROOT")
  unverified = profile.new(target, "mybb18")
  target.snapshot(write: true) do
    unverified.write(member: 901, fields: { "engine" => "rubyboard", "locale" => "es-ES" }, issue: issue)
    fields = unverified.read(members: Set[901], issue: issue).to_h.fetch(901)
    raise "Unverified language" unless issues == [901, 901] && !fields.key?("locale") && fields["language"] == "english"
  end
end
puts "MyBB 1.8 native formatter, #{profile::HOURS.size} offsets, date/time selectors, languages, remapping, rollback and reduced schema passed"
