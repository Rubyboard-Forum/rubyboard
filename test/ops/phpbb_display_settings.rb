#!/usr/bin/env ruby
require "fileutils"
require "json"
require "open3"
require "set"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_display_settings"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB display settings prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,28}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

def check(condition, message)
  raise message unless condition
end

def readers(db, engine, issues, ids)
  BoardMove::PhpbbDisplaySettings.new(db, engine).read(members: ids.to_set, issue: ->(*args) { issues << args }).to_h
end

def php_offsets(zone, root)
  code = <<~PHP
    define('IN_PHPBB', true);
    require $argv[1] . '/includes/functions.php';
    require $argv[1] . '/includes/functions_user.php';
    if (phpbb_validate_timezone($argv[2]) !== false) { throw new Exception('Stock timezone validation failed'); }
    $zone = new DateTimeZone($argv[2]);
    $a = new DateTimeImmutable('2025-01-15 12:00:00 UTC');
    $b = new DateTimeImmutable('2025-07-15 12:00:00 UTC');
    echo json_encode([$zone->getOffset($a) / 60, $zone->getOffset($b) / 60]);
  PHP
  output, errors, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "error_reporting=8191", "-r", code, root, zone)
  check(status.success?, "Stock phpBB timezone verification failed: #{errors}")
  JSON.parse(output)
end

def php_legacy_times(zone, dst, root)
  code = <<~PHP
    define('IN_PHPBB', true);
    require $argv[1] . '/includes/session.php';
    $user = new user();
    $user->timezone = (float) $argv[2] * 3600;
    $user->dst = (int) $argv[3] * 3600;
    $user->lang = array('datetime' => array());
    echo json_encode([$user->format_date(gmmktime(12, 0, 0, 1, 15, 2025), 'H:i', true),
      $user->format_date(gmmktime(12, 0, 0, 7, 15, 2025), 'H:i', true)]);
  PHP
  output, errors, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "error_reporting=8191", "-r", code, root, zone.to_s, dst.to_s)
  check(status.success?, "Stock phpBB 3.0 time formatting failed: #{errors}")
  JSON.parse(output)
end

legacy = engine == "phpbb30"
previous_media = ENV.delete("MEDIA_ROOT")
issues = []
issue = ->(*args) { issues << args }
begin
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Display settings test prefix already exists")
  timezone_schema = legacy ? "DECIMAL(5,2) NOT NULL DEFAULT 0, user_dst TINYINT UNSIGNED NOT NULL DEFAULT 0" : "VARCHAR(100) NOT NULL DEFAULT ''"
  date_length = legacy ? 30 : 64
  db.query(<<~SQL)
    CREATE TABLE {prefix}users (
      user_id MEDIUMINT UNSIGNED PRIMARY KEY, user_type TINYINT NOT NULL DEFAULT 1,
      user_timezone #{timezone_schema}, user_lang VARCHAR(30) NOT NULL DEFAULT '',
      user_dateformat VARCHAR(#{date_length}) NOT NULL DEFAULT 'd M Y H:i',
      group_id MEDIUMINT UNSIGNED NOT NULL DEFAULT 0, user_permissions TEXT NOT NULL,
      user_password VARCHAR(255) NOT NULL DEFAULT 'synthetic-only', user_allow_pm TINYINT DEFAULT 0,
      user_allow_viewonline TINYINT DEFAULT 0, user_email VARCHAR(100) DEFAULT 'sample@example.invalid'
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3
  SQL
  db.query("CREATE TABLE {prefix}lang (lang_id MEDIUMINT UNSIGNED PRIMARY KEY, lang_iso VARCHAR(30) NOT NULL) ENGINE=InnoDB")
  %w[en es es_x_tu en_us de].each_with_index { |slug, index| db.insert("lang", lang_id: index + 1, lang_iso: slug) }
  ids = [1, *10..22, *1000..1260]
  ids.each do |id|
    db.insert("users", user_id: id, user_type: [1, 21].include?(id) ? 2 : 1, user_permissions: "never changed")
  end
  date_format = "|d M Y|, H:i"
  source = { 10 => [legacy ? "5.75" : "Europe/Madrid", 0, "es", date_format],
    11 => [legacy ? "-3.50" : "America/St_Johns", 1, "en", "D M d, Y g:i a"],
    12 => [legacy ? "0" : "UTC", 0, "", "d/m/Y H:i"],
    13 => [legacy ? "5.50" : "+05:30", 0, "es_x_tu", "j \\d\\e F, Y H:i"],
    14 => [legacy ? "-9.50" : "-09:30", 0, "de", "Y-m-d H:i"],
    15 => [legacy ? "0.01" : "Not/A_Timezone", 0, "missing_pack", "<unsafe>"],
    16 => [legacy ? "1.00" : "Europe/Paris", 2, "../en", "bad\nformat"],
    17 => [legacy ? "12.75" : "Asia/Kathmandu", 0, "en_us", "Y年n月j日 H:i"] }
  source.each do |member, (zone, dst, lang, date)|
    changes = { "user_timezone" => zone, "user_lang" => lang, "user_dateformat" => date }
    changes["user_dst"] = dst if legacy
    db.update("users", "user_id", member, changes)
  end
  db = BoardTransfer::Database.new(connection, prefix)
  included = Set[1, *10..17, 21, *1000..1260, 9999]
  before = db.query("SELECT * FROM {prefix}users ORDER BY user_id").rows
  actual = db.snapshot { readers(db, engine, issues, included) }
  expected_ids = Set[*10..17, *1000..1260]
  expected_ids.delete(16) if legacy
  check(actual.keys.to_set == expected_ids, "Source read did not preserve the batched member scope")
  check(actual[10].slice("engine", "language", "locale", "date_format") == { "engine" => engine, "language" => "es", "locale" => "es-ES", "date_format" => date_format }, "Spanish locale or native date format lost")
  check(actual[11]["locale"] == "en-GB" && actual[12]["language"] == "" && !actual[12].key?("locale"), "English or inherited language lost")
  check(actual[14]["language"] == "de" && !actual[14].key?("locale") && actual[17]["locale"] == "en", "Raw installed language or US English locale lost")
  check(actual[17]["date_format"] == source[17].last, "Unicode date format lost")
  check(actual[15] == { "engine" => engine, "language" => "missing_pack" }, "Unsupported timezone or unsafe date format retained")
  check(!actual.fetch(16, {}).key?("language") && !actual.fetch(16, {}).key?("date_format"), "Malformed language or date format retained")
  check([15, 16].all? { |id| issues.any? { |kind, target, reason| kind == "display" && target == id && !reason.empty? } }, "Missing omission report")
  if legacy
    check(actual[10].slice("offset", "dst") == { "offset" => 345, "dst" => 0 }, "Quarter-hour standard offset lost")
    check(actual[11].slice("offset", "dst") == { "offset" => -210, "dst" => 1 }, "Legacy DST switch or negative offset lost")
    check(!actual.key?(16) || !actual[16].key?("offset"), "Invalid legacy DST state retained")
  else
    check(actual[10].slice("zone", "dst") == { "zone" => "Europe/Madrid", "dst" => 2 }, "Modern region or automatic DST lost")
    check(actual[11].slice("zone", "dst") == { "zone" => "America/St_Johns", "dst" => 2 }, "Named half-hour region lost")
    check(actual[13].slice("offset", "dst") == { "offset" => 330, "dst" => 0 }, "Fixed positive offset lost")
    check(actual[14].slice("offset", "dst") == { "offset" => -570, "dst" => 0 }, "Fixed negative offset lost")
  end
  check(db.query("SELECT * FROM {prefix}users ORDER BY user_id").rows == before, "Source member data changed")
  check(issues.none? { |_, _, reason| reason.include?("missing_pack") || reason.include?("<unsafe>") }, "Omission leaked preference content")

  db.snapshot(write: true, commit: false) do
    adapter = BoardMove::PhpbbDisplaySettings.new(db, engine)
    expected = actual.values_at(10, 11, 12, 13, 14, 17)
    expected.each_with_index do |record, index|
      restored = record.merge("theme" => "midnight", "avatar" => false, "role" => "admin", "user_allow_pm" => 1, "user_allow_viewonline" => 1)
      check(adapter.write(member: 1000 + index, fields: restored, issue: issue), "Destination settings not restored")
    end
    returned = readers(db, engine, issues, (1000..1005).to_a)
    check(returned.values == expected, "Same-engine return changed display preferences: #{returned.values.zip(expected).reject { |a, b| a == b }.inspect}")

    adapter.write(member: 1010, fields: { "engine" => "rubyboard", "locale" => "es-ES", "zone" => "UTC" }, issue: issue)
    adapter.write(member: 1011, fields: { "engine" => "phpbb30", "language" => "en", "offset" => 345, "dst" => 0 }, issue: issue)
    adapter.write(member: 1012, fields: { "engine" => "phpbb30", "language" => "es_x_tu", "offset" => -210, "dst" => 1 }, issue: issue)
    adapter.write(member: 1013, fields: { "engine" => "phpbb33", "language" => "uninstalled", "zone" => "Europe/Madrid", "dst" => 2 }, issue: issue)
    adapter.write(member: 1014, fields: { "engine" => "smf21", "language" => "english", "locale" => "en-GB", "date_format" => "Y/m/d H:i", "time_format" => "H:i" }, issue: issue)
    adapter.write(member: 1015, fields: { "engine" => engine, "language" => "../es", "date_format" => "<unsafe>", "zone" => "../../etc/passwd" }, issue: issue)
    adapter.write(member: 1016, fields: { "engine" => engine, "offset" => 60, "dst" => 2 }, issue: issue)
    adapter.write(member: 1017, fields: { "engine" => engine, "date_format" => "Y/m/d " * 24 }, issue: issue)
    adapter.write(member: 1, fields: { "engine" => engine, "language" => "es" }, issue: issue)
    adapter.write(member: 21, fields: { "engine" => engine, "language" => "es" }, issue: issue)
    adapter.write(member: 9999, fields: { "engine" => engine, "language" => "es" }, issue: issue)
    native = db.query("SELECT user_id,user_timezone,#{'user_dst,' if legacy}user_lang,user_dateformat FROM {prefix}users WHERE user_id BETWEEN 1010 AND 1017 ORDER BY user_id").rows
    values = readers(db, engine, issues, (1010..1017).to_a)
    check(values[1010]["locale"] == "es-ES", "Canonical locale did not select installed pack")
    check(values[1011].values_at("offset", "dst") == [345, 0], "Exact cross-version fixed offset lost")
    check(values[1012]["language"] == "es_x_tu" && values[1013]["language"] == "", "Exact language or missing pack handling changed")
    check(values[1014].values_at("language", "date_format") == ["en", "d M Y H:i"], "Mismatching format origin altered destination")
    check([1015, 1016, 1017].all? { |id| values[id]["date_format"] == "d M Y H:i" && values[id]["language"] == "" }, "Invalid setting changed defaults")
    check([1, 21, 9999, 1013, 1014, 1015, 1016, 1017].all? { |id| issues.any? { |kind, target, _| kind == "display" && target == id } }, "Destination omission was not reported")
    if legacy
      check(values[1012].values_at("offset", "dst") == [-210, 1], "Legacy DST state did not round-trip")
      check(values[1013].values_at("offset", "dst") == [0, 0], "Automatic DST was approximated in 3.0")
      if ENV["PHPBB_ROOT"]
        zones = native.to_h { |id, zone, dst, *_| [id, [zone, dst]] }
        check(php_legacy_times(*zones.fetch(1011), ENV.fetch("PHPBB_ROOT")) == ["17:45", "17:45"], "Legacy quarter-hour offset changed by season")
        check(php_legacy_times(*zones.fetch(1012), ENV.fetch("PHPBB_ROOT")) == ["09:30", "09:30"], "Legacy manual DST changed by season")
      end
    else
      check(!values[1012].key?("zone") && !values[1012].key?("offset"), "Manual DST-on was approximated in modern phpBB")
      check(values[1013].values_at("zone", "dst") == ["Europe/Madrid", 2], "Named region not restored")
      if ENV["PHPBB_ROOT"]
        zones = native.to_h { |id, zone, *_| [id, zone] }
        check(php_offsets(zones.fetch(1011), ENV.fetch("PHPBB_ROOT")) == [345, 345], "Fixed offset did not remain fixed in summer")
        check(php_offsets(zones.fetch(1013), ENV.fetch("PHPBB_ROOT")) == [60, 120], "Named zone summer/winter rendering changed")
      end
    end
    untouched = %w[group_id user_permissions user_password user_allow_pm user_allow_viewonline user_email]
    check(db.query("SELECT COUNT(*) FROM {prefix}users WHERE group_id<>0 OR user_permissions<>'never changed' OR user_password<>'synthetic-only' OR user_allow_pm<>0 OR user_allow_viewonline<>0 OR user_email<>'sample@example.invalid'").rows == [[0]], "Non-display account fields changed: #{untouched.join(',')}")
    check(db.query("SELECT user_lang FROM {prefix}users WHERE user_type=2 ORDER BY user_id").rows == [[""], [""]], "Anonymous or bot member changed")
  end
  check(db.query("SELECT * FROM {prefix}users ORDER BY user_id").rows == before, "Rehearsal left database changes")

  # A language row can outlive its actual language files. The stock UCP
  # registry alone is sufficient on a DB-only copy, but full clone writes
  # must also verify the common language file without following symlinks.
  Dir.mktmpdir("rb-phpbb-language-") do |root|
    ENV["MEDIA_ROOT"] = root
    FileUtils.mkdir_p(File.join(root, "language/es"))
    File.write(File.join(root, "language/es/common.php"), "synthetic language file")
    FileUtils.mkdir_p(File.join(root, "language/en"))
    File.symlink(File.join(root, "language/es/common.php"), File.join(root, "language/en/common.php"))
    File.symlink(File.join(root, "language/es"), File.join(root, "language/es_x_tu"))
    db.snapshot(write: true, commit: false) do
      adapter = BoardMove::PhpbbDisplaySettings.new(db, engine)
      check(adapter.write(member: 1020, fields: { "engine" => engine, "language" => "es" }, issue: issue), "Installed exact language file not restored")
      { 1021 => "en", 1022 => "es_x_tu", 1023 => "de" }.each do |member, lang|
        check(!adapter.write(member: member, fields: { "engine" => engine, "language" => lang }, issue: issue), "Missing or symlinked language file accepted")
        check(issues.any? { |kind, id, reason| kind == "display" && id == member && reason.include?("language") }, "Unverified language write lacked warning")
      end
      check(readers(db, engine, issues, Set[1020, 1021, 1022, 1023]).values.map { |record| record["language"] } == ["es", "", "", ""], "Unverified language reached destination")
      check(readers(db, engine, issues, Set[11])[11]["locale"] == "en-GB", "Full clone file check changed source language extraction")
    end
  ensure
    ENV.delete("MEDIA_ROOT")
  end

  reduced = BoardTransfer::Database.new(connection, prefix + "r_")
  check(reduced.table_names.empty?, "Reduced schema test prefix already exists")
  check(readers(reduced, engine, issues, Set[10]).empty?, "Missing users table caused an unexpected record")
  reduced.query("CREATE TABLE {prefix}users (user_id MEDIUMINT UNSIGNED PRIMARY KEY, user_lang VARCHAR(5) NOT NULL DEFAULT '', user_dateformat VARCHAR(12) NOT NULL DEFAULT 'd M Y H:i') ENGINE=InnoDB")
  reduced.insert("users", user_id: 10, user_lang: "es")
  # A language row can outlive its actual language files. The stock UCP
  # registry alone is sufficient on a DB-only copy, but full clone writes
  # must also verify the common language file without following symlinks.
  Dir.mktmpdir("rb-phpbb-language-") do |root|
    ENV["MEDIA_ROOT"] = root
    FileUtils.mkdir_p(File.join(root, "language/es"))
    File.write(File.join(root, "language/es/common.php"), "synthetic language file")
    FileUtils.mkdir_p(File.join(root, "language/en"))
    File.symlink(File.join(root, "language/es/common.php"), File.join(root, "language/en/common.php"))
    File.symlink(File.join(root, "language/es"), File.join(root, "language/es_x_tu"))
    db.snapshot(write: true, commit: false) do
      adapter = BoardMove::PhpbbDisplaySettings.new(db, engine)
      check(adapter.write(member: 1020, fields: { "engine" => engine, "language" => "es" }, issue: issue), "Installed exact language file not restored")
      { 1021 => "en", 1022 => "es_x_tu", 1023 => "de" }.each do |member, lang|
        check(!adapter.write(member: member, fields: { "engine" => engine, "language" => lang }, issue: issue), "Missing or symlinked language file accepted")
        check(issues.any? { |kind, id, reason| kind == "display" && id == member && reason.include?("language") }, "Unverified language write lacked warning")
      end
      check(readers(db, engine, issues, Set[1020, 1021, 1022, 1023]).values.map { |record| record["language"] } == ["es", "", "", ""], "Unverified language reached destination")
      check(readers(db, engine, issues, Set[11])[11]["locale"] == "en-GB", "Full clone file check changed source language extraction")
    end
  ensure
    ENV.delete("MEDIA_ROOT")
  end

  reduced = BoardTransfer::Database.new(connection, prefix + "r_")
  check(readers(reduced, engine, issues, Set[10])[10] == { "engine" => engine, "language" => "es", "date_format" => "d M Y H:i" }, "Reduced schema invented a timezone or verified a missing pack")
  reduced.snapshot(write: true, commit: false) do
    adapter = BoardMove::PhpbbDisplaySettings.new(reduced, engine)
    check(!adapter.write(member: 10, fields: { "engine" => engine, "language" => "en", "zone" => "UTC", "date_format" => "D M d, Y g:i a" }, issue: issue), "Absent language pack or undersized columns silently written")
    check(adapter.write(member: 10, fields: { "engine" => engine, "date_format" => "Y-m-d H:i" }, issue: issue), "Usable setting skipped on reduced schema")
  end
  puts "#{engine}: display settings pass (member scope, native round trip, cross-version, language, seasons, reduced schema, isolation)"
ensure
  ENV["MEDIA_ROOT"] = previous_media
  connection.close
end
