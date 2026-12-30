#!/usr/bin/env ruby
# Use a freshly initialized disposable stock SMF installer schema. All
# fixture members, settings and write tests are rolled back.
require "trilogy"
require "tmpdir"
require "fileutils"
require "open3"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/display_record"
require_relative "../../lib/board_move/smf_display_settings"

engine = ARGV.fetch(0)
abort "Use a fresh disposable SMF installer schema" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21].include?(engine)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))

def check(value, message)
  raise message unless value
end

def setting(db, key, value)
  db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('#{key}',CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4)) ON DUPLICATE KEY UPDATE value=VALUES(value)")
end

def render_native(engine, zone, relative, board_zone, board_offset, format)
  # Exercise the actual stock timeformat() function without starting a
  # forum application or changing the native database. A blank member zone
  # has already inherited the board zone, as in SMF's LoadUserSettings.
  code = <<~PHP
    define('SMF', 1);
    ini_set('display_errors', 'stderr');
    $sourcedir = $argv[1] . '/Sources';
    $p = json_decode($argv[2], true, flags: JSON_THROW_ON_ERROR);
    require $sourcedir . '/Subs.php';
    date_default_timezone_set($p['board_zone']);
    $modSettings = ['todayMod' => 0, 'default_timezone' => $p['board_zone'], 'time_offset' => $p['board_offset']];
    $user_info = ['id' => 1, 'time_format' => $p['format'], 'time_offset' => $p['relative']];
    $user_settings = ['id_member' => 1, 'timezone' => $p['zone'] ?: $p['board_zone']];
    $context = ['server' => ['is_windows' => false]];
    $txt = ['lang_locale' => 'C', 'time_am' => 'AM', 'time_pm' => 'PM'];
    $smcFunc = ['ucwords' => 'ucwords', 'strtoupper' => 'strtoupper', 'strtolower' => 'strtolower'];
    echo json_encode(array_map(fn($t) => timeformat($t, false), $p['dates']));
  PHP
  dates = [Time.utc(2025, 1, 15, 12).to_i, Time.utc(2025, 7, 15, 12).to_i]
  body = JSON.generate(engine: engine, zone: zone, relative: relative, board_zone: board_zone, board_offset: board_offset, format: format, dates: dates)
  output, errors, status = Open3.capture3(ENV.fetch("PHP", "php"), "-r", code, ENV.fetch("SMF_ROOT"), body)
  raise "Native SMF time formatter failed: #{errors.lines.first(5).join}" unless status.success?
  JSON.parse(output)
end

old_root = ENV["MEDIA_ROOT"]
begin
  modern = engine == "smf21"
  version = db.query("SELECT value FROM {prefix}settings WHERE variable='smfVersion'").rows.dig(0, 0)
  check(version.start_with?(modern ? "2.1." : "2.0."), "Incorrect native fixture release")
  check(db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]], "Use empty synthetic members")
  db.require_transactional!(%w[members settings themes])
  Dir.mktmpdir("smf-display-files") do |directory|
    root = Pathname.new(directory).realpath
    ENV["MEDIA_ROOT"] = root.to_s
    theme = root.join("Themes/default")
    languages = theme.join("languages")
    FileUtils.mkdir_p(languages)
    british = modern ? "english_british" : "english_british-utf8"
    spanish = modern ? "spanish_es" : "spanish_es-utf8"
    { "english" => "en_US", british => "en_GB", spanish => "es_ES", "french" => "fr_FR" }.each do |slug, locale|
      # Synthetic installed-pack headers, deliberately never executed.
      languages.join("index.#{slug}.php").write("<?php\n\$txt['lang_locale'] = '#{locale}';\n")
    end
    db.snapshot(write: true, commit: false) do
      db.query("UPDATE {prefix}themes SET value=CONVERT(X'#{theme.to_s.unpack1('H*')}' USING utf8mb4) WHERE id_theme=1 AND id_member=0 AND variable='theme_dir'")
      setting(db, "default_timezone", "UTC")
      setting(db, "time_offset", "0.5") unless modern
      setting(db, "userLanguage", "1")
      accounts = BoardMove::NativeAccounts.new(db, engine, "smf-display-fixture")
      261.times { |index| accounts.add({ "id" => index + 1, "name" => "Fixture#{index + 1}", "time" => Time.now.to_i - 60 }) }
      a, b, inherited, invalid, unresolved, french, replay, different, manual, automatic, fraction, city, omitted, replay_inherit, excluded = accounts.ids.values_at(*(1..15))
      date = "%Y-%m-%d, %H:%M:%S"
      seed = ->(id, offset, language, format, zone = nil) do
        fields = { time_offset: offset, lngfile: language, time_format: format }
        fields[:timezone] = zone if modern
        db.update("members", "id_member", id, fields)
      end
      seed.call(a, modern ? "1" : "5.75", spanish, date, "Europe/Madrid")
      seed.call(b, "-3.5", british, "%B %d, %Y, %I:%M:%S %p", "Etc/GMT+3")
      seed.call(inherited, "0", "", "", "")
      seed.call(invalid, "0.12345", "../bad", "<b>%Y</b>", "Fake/Timezone")
      seed.call(unresolved, "5.5", "english", "%d %B %Y, %H:%M:%S", "")
      seed.call(french, "0", "french", date, "UTC")
      seed.call(excluded, "1", spanish, date, "Europe/Paris")
      members = accounts.ids.values.to_set - [excluded]
      issues = []
      report = ->(kind, id, reason) { issues << [kind, id, reason] }
      adapter = BoardMove::SmfDisplaySettings.new(db, engine)
      returned = adapter.read(members: members, issue: report).to_h
      check(returned.keys.to_set == members - [invalid], "Batched reads lost or widened selected members")
      returned.each_value { |fields| BoardMove::DisplayRecord.validate_fields!(fields) }
      check(returned[a].values_at("language", "locale", "time_format") == [spanish, "es-ES", date], "Spanish and native format changed")
      check(returned[b].values_at("language", "locale") == [british, "en-GB"], "British English pack not recognized")
      check(returned[french]["language"] == "french" && !returned[french].key?("locale"), "Unsupported locale invented or raw language lost")
      check(returned[inherited]["language"] == "" && returned[inherited]["time_format"] == "", "Inherited settings changed")
      check(!returned.key?(invalid), "Malformed native display setting accepted")

      if modern
        check(returned[a].values_at("zone", "dst", "relative_offset", "site_zone") == ["Europe/Madrid", 2, 60, "UTC"], "IANA zone or legacy offset changed")
        check(returned[b].values_at("zone", "offset", "dst", "relative_offset") == ["Etc/GMT+3", -180, 0, -210], "Fixed IANA zone changed")
        check(returned[inherited].values_at("zone", "zone_inherited", "relative_offset") == ["UTC", true, 0], "Inherited zone not identified")
        check(returned[unresolved]["relative_offset"] == 330 && !returned[unresolved].key?("zone") && !returned[unresolved].key?("offset"), "Legacy native zone guess exported as certain")
      else
        check(returned[a].values_at("offset", "dst", "relative_offset", "site_zone", "site_offset") == [375, 0, 345, "UTC", 30], "Absolute and relative quarter-hour offsets changed")
        check(returned[b].values_at("offset", "relative_offset") == [-180, -210], "Negative fractional offset changed")
        check(returned[inherited].values_at("offset", "relative_offset") == [30, 0], "Board offset disappeared")
      end

      guard_columns = %w[passwd email_address show_online is_activated id_group additional_groups id_post_group]
      guards = ->(id) { db.query("SELECT #{guard_columns.join(',')} FROM {prefix}members WHERE id_member=#{id}").rows.first }
      before = guards.call(replay)
      adapter.write(member: replay, fields: returned.fetch(a).merge("avatar" => "red", "theme" => "midnight"), issue: report)
      new_fields = adapter.read(members: [replay], issue: report).to_h.fetch(replay)
      check(new_fields == returned[a] && guards.call(replay) == before, "Exact native replay changed display fields or account protection")
      adapter.write(member: replay_inherit, fields: returned.fetch(inherited), issue: report)
      check(adapter.read(members: [replay_inherit], issue: report).to_h.fetch(replay_inherit) == returned[inherited], "Inherited display settings did not replay")
      adapter.write(member: french, fields: { "engine" => engine, "language" => "french" }, issue: report)
      check(db.query("SELECT lngfile FROM {prefix}members WHERE id_member=#{french}").rows == [["french"]], "Verified unsupported native pack lost on same-family restore")

      clocks = ->(id) { db.query("SELECT #{modern ? 'timezone,' : ''}time_offset,lngfile FROM {prefix}members WHERE id_member=#{id}").rows.first }
      original_automatic, original_fraction, original_city = [automatic, fraction, city].map { |id| clocks.call(id).first }
      adapter.write(member: manual, fields: { "engine" => "mybb18", "offset" => -300, "dst" => 1, "locale" => "es-ES" }, issue: report)
      adapter.write(member: automatic, fields: { "engine" => "mybb18", "offset" => 300, "dst" => 2, "dst_active" => 1 }, issue: report)
      adapter.write(member: fraction, fields: { "engine" => "rubyboard", "offset" => 330, "dst" => 0, "locale" => "en-GB" }, issue: report)
      adapter.write(member: city, fields: { "engine" => "rubyboard", "zone" => "Europe/Madrid" }, issue: report)
      if modern
        check(clocks.call(manual) == ["Etc/GMT+4", 0.0, spanish] && clocks.call(city).first == "Europe/Madrid", "Exact fixed or named zone write changed")
        check(clocks.call(automatic).first == original_automatic && clocks.call(fraction).first == original_fraction, "Auto daylight or half-hour zone approximated")
      else
        check(clocks.call(manual) == [-4.5, spanish] && clocks.call(fraction) == [5.0, british], "Fixed-offset conversion changed")
        check(clocks.call(automatic).first == original_automatic && clocks.call(city).first == original_city, "Automatic named daylight zone approximated")
      end
      adapter.write(member: omitted, fields: { "engine" => "mybb18", "date_format" => "Y-m-d", "time_format" => "H:i", "language" => "none" }, issue: report)
      check(db.query("SELECT lngfile,time_format FROM {prefix}members WHERE id_member=#{omitted}").rows == [["", ""]], "Unsupported native format or language restored")

      if ENV["SMF_ROOT"]
        native = clocks.call(replay)
        zone, relative = modern ? native.take(2) : ["", native.first]
        times = render_native(engine, zone, relative, "UTC", modern ? 0 : 0.5, "%Y-%m-%d %H:%M")
        expected = modern ? ["2025-01-15 13:00", "2025-07-15 14:00"] : ["2025-01-15 18:15", "2025-07-15 18:15"]
        check(times == expected, "Stock SMF winter/summer display changed: #{times.inspect}")
        native = clocks.call(manual)
        zone, relative = modern ? native.take(2) : ["", native.first]
        fixed_times = render_native(engine, zone, relative, "UTC", modern ? 0 : 0.5, "%Y-%m-%d %H:%M")
        check(fixed_times == ["2025-01-15 08:00", "2025-07-15 08:00"], "Fixed native daylight adjustment changed across seasons")
        puts "SMF #{version} stock timeformat winter/summer #{times.join(' / ')} passed"
      end

      # Alternate board anchors must not silently change a member's clock.
      setting(db, "default_timezone", "Europe/Madrid")
      setting(db, "time_offset", "0") unless modern
      other_board = BoardMove::SmfDisplaySettings.new(db, engine)
      if modern
        other_board.write(member: different, fields: returned.fetch(inherited), issue: report)
        check(clocks.call(different).first == "UTC", "Changed board did not preserve original inherited timezone explicitly")
        other_board.write(member: automatic, fields: returned.fetch(unresolved), issue: report)
        check(clocks.call(automatic).first == original_automatic && clocks.call(automatic)[1] == 0.0, "Legacy offset guessed on different board anchor")
        other_board.write(member: replay, fields: returned.fetch(a), issue: report)
        check(clocks.call(replay).first == "Europe/Madrid", "Explicit named zone lost on different destination board")
      else
        anchored = other_board.read(members: [a], issue: report).to_h.fetch(a)
        check(anchored.values_at("relative_offset", "site_zone", "site_offset") == [345, "Europe/Madrid", 0] &&
          !anchored.key?("offset") && !anchored.key?("zone"), "Variable board timezone collapsed to a single UTC offset")
        other_board.write(member: different, fields: anchored, issue: report)
        check(clocks.call(different).first == 5.75, "Exact board-relative replay unavailable")
        if ENV["SMF_ROOT"]
          shifted = render_native(engine, "", clocks.call(different).first, "Europe/Madrid", 0, "%Y-%m-%d %H:%M")
          check(shifted == ["2025-01-15 18:45", "2025-07-15 19:45"], "Board-relative legacy daylight behavior changed")
        end
        setting(db, "default_timezone", "UTC")
        third_board = BoardMove::SmfDisplaySettings.new(db, engine)
        third_board.write(member: automatic, fields: anchored, issue: report)
        check(clocks.call(automatic).first == 0.0, "Unanchored time offset replayed on a different board")
        third_board.write(member: different, fields: returned.fetch(a), issue: report)
        check(clocks.call(different).first == 6.25, "Absolute offset not preserved across different fixed board offsets")
      end

      db.query("DELETE FROM {prefix}settings WHERE variable='default_timezone'")
      unknown = BoardMove::SmfDisplaySettings.new(db, engine).read(members: [inherited], issue: report).to_h.fetch(inherited)
      check(!unknown.key?("site_zone") && !unknown.key?("zone") && !unknown.key?("offset"), "Unknown PHP timezone silently treated as UTC")

      # A path to an uninstalled pack or to a symlink outside the clone may
      # never enable a language. The source preference remains reviewable.
      languages.join("index.#{spanish}.php").unlink
      languages.join("index.#{spanish}.php").make_symlink(__FILE__)
      BoardMove::SmfDisplaySettings.new(db, engine).write(member: omitted, fields: { "engine" => "rubyboard", "locale" => "es-ES" }, issue: report)
      check(db.query("SELECT lngfile FROM {prefix}members WHERE id_member=#{omitted}").rows == [[""]], "Missing or foreign language pack selected")
      check(issues.all? { |kind, id, reason| kind == "display" && members.include?(id) && !reason.match?(/\.\.\/bad|<b>|Fake\/Timezone/) }, "Display issues leaked unsafe native values")
      check(issues.any? { |_, _, reason| reason.include?("cannot represent") } && issues.any? { |_, _, reason| reason.include?("language pack unavailable") }, "Unsupported destination settings were silent")
    end
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]], "Rollback left display fixtures")

  # A reduced fixture with no timezone/settings/themes columns still reads
  # and writes the supported native inherited format and language only.
  limited = BoardTransfer::Database.new(connection, "rb_display_limited_")
  check(limited.table_names.empty?, "Choose a fresh reduced test prefix")
  limited.query("CREATE TABLE {prefix}members (id_member INT PRIMARY KEY,lngfile VARCHAR(80),time_format VARCHAR(80)) ENGINE=InnoDB")
  limited.query("CREATE TABLE {prefix}settings (variable VARCHAR(80)) ENGINE=InnoDB")
  limited.query("CREATE TABLE {prefix}themes (id_theme INT) ENGINE=InnoDB")
  begin
    limited.query("INSERT INTO {prefix}members VALUES (1,'english','%Y-%m-%d'),(2,'','')")
    limited = BoardTransfer::Database.new(connection, "rb_display_limited_")
    adapter = BoardMove::SmfDisplaySettings.new(limited, engine)
    report = ->(*) {}
    result = adapter.read(members: Set.new([1]), issue: report).to_h.fetch(1)
    check(result == { "engine" => engine, "language" => "english", "locale" => "en", "time_format" => "%Y-%m-%d" }, "Reduced display schema read changed")
    limited.snapshot(write: true, commit: false) do
      adapter.write(member: 2, fields: { "engine" => engine, "language" => "", "time_format" => "%Y-%m-%d", "zone" => "Europe/Madrid" }, issue: report)
      check(limited.query("SELECT lngfile,time_format FROM {prefix}members WHERE id_member=2").rows == [["", "%Y-%m-%d"]], "Reduced schema failed safe format write")
    end
  ensure
    limited.query("DROP TABLE {prefix}themes, {prefix}settings, {prefix}members")
  end
  puts "SMF #{version}: batched display settings, site/relative/absolute clocks, inheritance, exact language/format replay, unsupported omission, reduced schema and rollback passed"
ensure
  ENV["MEDIA_ROOT"] = old_root
  connection.close
end
