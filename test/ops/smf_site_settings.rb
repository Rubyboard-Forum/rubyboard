#!/usr/bin/env ruby
# Use a freshly initialized disposable stock SMF installer schema and source.
# All fixture settings and native settings writes are rolled back.
require "trilogy"
require "tmpdir"
require "pathname"
require "digest"
require "open3"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/site_settings_record"
require_relative "../../lib/board_move/smf_site_settings"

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

def theme(db, key, value)
  db.query("INSERT INTO {prefix}themes (id_theme,id_member,variable,value) VALUES (1,0,'#{key}',CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4)) ON DUPLICATE KEY UPDATE value=VALUES(value)")
end

def stock_news(raw, engine)
  code = <<~'PHP'
    define('SMF', 1);
    define('WIRELESS', false);
    ini_set('display_errors', 'stderr');
    $sourcedir = $argv[1] . '/Sources';
    $scripturl = 'http://127.0.0.1/index.php';
    $context = ['utf8' => true, 'character_set' => 'UTF-8', 'server' => ['complex_preg_chars' => true]];
    $modSettings = ['enableBBC' => 1, 'enablePostHTML' => 1, 'autoLinkUrls' => 1,
      'smileys_url' => 'http://127.0.0.1/smiley', 'tld_regex' => '(?:com|org|invalid)'];
    $smcFunc = ['htmlspecialchars' => 'htmlspecialchars', 'strlen' => 'mb_strlen', 'substr' => 'mb_substr',
      'strtolower' => 'mb_strtolower', 'strpos' => 'mb_strpos', 'json_encode' => 'json_encode',
      'db_query' => fn(...$args) => new ArrayIterator([['code' => ':)', 'filename' => 'smiley.gif', 'description' => 'Smile']]),
      'db_fetch_assoc' => function($r) { if (!$r->valid()) return false; $value=$r->current(); $r->next(); return $value; },
      'db_free_result' => fn($r) => null];
    $user_info = ['id' => 0, 'language' => 'english', 'time_offset' => 0, 'time_format' => '%Y', 'smiley_set' => 'default'];
    $txt = array_fill_keys(['icon_cheesy','icon_rolleyes','icon_angry','icon_smiley','icon_wink','icon_grin','icon_sad','icon_shocked',
      'icon_cool','icon_tongue','icon_huh','icon_embarrassed','icon_lips','icon_kiss','icon_cry','icon_undecided'], 'Smiley');
    $txt += ['lang_character_set' => 'UTF-8', 'lang_locale' => 'en_US', 'code' => 'Code', 'quote' => 'Quote',
      'code_select' => 'Select', 'code_shrink' => 'Shrink', 'code_expand' => 'Expand',
      'quote_from' => 'Quote from', 'search_on' => 'on'];
    $cache_enable = 0;
    $_SESSION = [];
    $_REQUEST = [];
    function allowedTo($permission) { return false; }
    require $sourcedir . '/Subs.php';
    require $sourcedir . '/Load.php';
    echo json_encode(parse_bbc(stream_get_contents(STDIN), true), JSON_THROW_ON_ERROR);
  PHP
  output, errors, status = Open3.capture3(ENV.fetch("PHP", "php"), "-r", code, ENV.fetch("SMF_ROOT"), stdin_data: raw)
  check(status.success?, "Stock #{engine} news parser failed: #{errors.lines.last(12).join}")
  JSON.parse(output)
end

old_root = ENV["MEDIA_ROOT"]
begin
  modern = engine == "smf21"
  version = db.query("SELECT value FROM {prefix}settings WHERE variable='smfVersion'").rows.dig(0, 0)
  check(version.start_with?(modern ? "2.1." : "2.0."), "Incorrect SMF fixture version")
  db.require_transactional!(%w[settings themes])
  original = db.query("SELECT variable,value FROM {prefix}settings ORDER BY variable").rows
  original_theme = db.query("SELECT id_member,id_theme,variable,value FROM {prefix}themes ORDER BY id_member,id_theme,variable").rows
  issues = []
  report = ->(kind, id, reason) { issues << [kind, id, reason] }
  Dir.mktmpdir("smf-site-settings") do |directory|
    root = Pathname.new(directory).realpath
    ENV["MEDIA_ROOT"] = root.to_s
    config = root.join("Settings.php")
    literal = <<~'PHP'
      <?php
      /* $mbname = 'Fake title'; */
      $mbname = 'Café & O\'Neil';
      $db_passwd = 'PRIVATE-FIXTURE-ONLY';
      file_put_contents(__DIR__ . '/unexpected-execution', 'no');
    PHP
    config.write(literal)
    config_digest = Digest::SHA256.file(config).hexdigest
    db.snapshot(write: true, commit: false) do
      { "defaultMaxTopics" => "43", "defaultMaxMessages" => "27", "default_timezone" => "UTC", "time_offset" => "0",
        "news" => "Welcome &amp; café", "allow_guestAccess" => "1", "theme_guests" => "1", "smiley_enable" => "0",
        "privateFixtureSetting" => "DO-NOT-MIGRATE-THIS" }.each { |key, value| setting(db, key, value) }
      theme(db, "site_slogan", "Club &amp; cameras &#91;safe&#93;")
      theme(db, "enable_news", "1")
      theme(db, "show_newsfader", "0")
      adapter = BoardMove::SmfSiteSettings.new(db, engine)
      fields = adapter.read(issue: report)
      BoardMove::SiteSettingsRecord.validate_fields!(fields)
      expected = { "name" => "Café & O'Neil", "tagline" => "Club & cameras [safe]", "announcement" => "Welcome & café",
        "topics_per_page" => 43, "posts_per_page" => 27, "zone" => "UTC" }
      check(fields == expected, "Stock site fields changed: #{fields.inspect}")
      check(!root.join("unexpected-execution").exist?, "PHP configuration was executed")
      check(issues.any? { |_, _, reason| reason.include?("XML-sensitive") }, "Native name XML caveat omitted")
      news = "Hi & <b>literal</b> [b]literal[/b] :) visit https://example.invalid, magnet:?xt=fixture or ssh://local"
      desired = { "name" => "Different name", "tagline" => "Clubs & <safe> [camera]", "announcement" => news,
        "topics_per_page" => 999, "posts_per_page" => 33, "zone" => "Europe/Madrid" }
      adapter.write(fields: desired, issue: report)
      check(Digest::SHA256.file(config).hexdigest == config_digest && !root.join("unexpected-execution").exist?, "Native PHP configuration changed")
      check(issues.any? { |_, _, reason| reason.include?("Set forum name manually") }, "Manual native name omission was silent")
      check(issues.any? { |_, _, reason| reason.include?("Clear SMF settings") }, "Native cache prerequisite omitted")
      replay = adapter.read(issue: report)
      check(replay == desired.merge("name" => expected["name"]), "Native settings replay changed: #{replay.inspect}")
      raw_slogan = db.query("SELECT value FROM {prefix}themes WHERE id_theme=1 AND id_member=0 AND variable='site_slogan'").rows.dig(0, 0)
      check(raw_slogan == "Clubs &amp; &lt;safe&gt; [camera]", "Native slogan was not escaped exactly once")
      raw_news = db.query("SELECT value FROM {prefix}settings WHERE variable='news'").rows.dig(0, 0)
      check(raw_news != news && !raw_news.match?(/[<>\[\]]|https:|:\)/), "Raw native news contains active syntax")
      if ENV["SMF_ROOT"]
        output = stock_news(raw_news, engine)
        check(!output.include?("<") && BoardMove::SmfSiteSettings.new(db, engine).send(:decode_text, output) == news,
          "Stock PHP BBC/HTML/smiley/autolink renderer did not preserve inert news text")
        puts "SMF #{version} stock news BBC/HTML/smiley/autolink parser passed"
      end
      check(db.query("SELECT value FROM {prefix}settings WHERE variable='privateFixtureSetting'").rows == [["DO-NOT-MIGRATE-THIS"]], "Unrelated config changed")
      check(db.query("SELECT value FROM {prefix}settings WHERE variable='allow_guestAccess'").rows == [["1"]], "Guest visibility changed")

      # Native page-size bounds and stale snapshots.
      adapter.write(fields: { "topics_per_page" => 1000, "posts_per_page" => 9999 }, issue: report)
      check(adapter.read(issue: report).values_at("topics_per_page", "posts_per_page") == [999, 33], "Native page limit bypassed")
      setting(db, "defaultMaxTopics", "65")
      adapter.write(fields: { "topics_per_page" => 66, "posts_per_page" => 42 }, issue: report)
      check(adapter.read(issue: report).values_at("topics_per_page", "posts_per_page") == [65, 42], "Stale settings overwritten or unrelated stable write lost")

      # Native clocks, explicit default and unsupported fixed/shifted states.
      adapter.write(fields: { "offset" => 330, "dst" => 1 }, issue: report)
      fields = adapter.read(issue: report)
      if modern
        check(fields["zone"] == "Europe/Madrid", "Fractional legacy clock approximated on SMF 2.1")
        adapter.write(fields: { "offset" => 0, "dst" => 0 }, issue: report)
        check(adapter.read(issue: report)["zone"] == "UTC", "UTC native clock replay failed")
      else
        check(fields.values_at("offset", "dst") == [390, 0] && !fields.key?("zone"), "Legacy native fixed clock shift changed")
        setting(db, "default_timezone", "Europe/Madrid")
        setting(db, "time_offset", "1.5")
        fields = adapter.read(issue: report)
        check(fields.keys.intersection(%w[zone offset dst]).empty?, "Legacy shifted daylight clock was guessed")
        adapter.write(fields: { "zone" => "Europe/Madrid" }, issue: report)
        check(adapter.read(issue: report)["zone"] == "Europe/Madrid", "Legacy IANA clock write failed")
      end

      # Announcement scopes and incompatible presentation are explicit omissions.
      setting(db, "news", "Private text")
      setting(db, "allow_guestAccess", "0")
      fields = adapter.read(issue: report)
      check(!fields.key?("announcement"), "Nonpublic native news exported")
      adapter.write(fields: { "announcement" => "New public announcement" }, issue: report)
      check(db.query("SELECT value FROM {prefix}settings WHERE variable='news'").rows == [["Private text"]], "Native private news was overwritten or public access broadened")
      setting(db, "allow_guestAccess", "1")
      db.query("DELETE FROM {prefix}settings WHERE variable='theme_guests'")
      check(!adapter.read(issue: report).key?("announcement"), "Unverified guest theme allowed news export")
      setting(db, "theme_guests", "1")
      setting(db, "news", "One\nTwo")
      check(!adapter.read(issue: report).key?("announcement"), "Multiple native news items collapsed")
      setting(db, "news", "[b]Bold[/b]")
      check(!adapter.read(issue: report).key?("announcement"), "Rich native news silently flattened")
      setting(db, "news", "magnet:?xt=fixture")
      check(!adapter.read(issue: report).key?("announcement"), "Potential native URI link silently flattened")
      setting(db, "news", "Plain")
      theme(db, "enable_news", "0")
      check(!adapter.read(issue: report).key?("announcement"), "Invisible native news exported")
      theme(db, "show_newsfader", "1")
      check(adapter.read(issue: report)["announcement"] == "Plain", "Public native news fader not recognized")
      theme(db, "show_newsfader", "0")
      adapter.write(fields: { "announcement" => "Replace" }, issue: report)
      check(db.query("SELECT value FROM {prefix}settings WHERE variable='news'").rows == [["Plain"]], "Changed visibility allowed stale announcement write")
      theme(db, "site_slogan", "<b>Rich</b>")
      check(!adapter.read(issue: report).key?("tagline"), "Rich native slogan silently flattened")
      adapter.write(fields: { "tagline" => "0" }, issue: report)
      check(adapter.read(issue: report)["tagline"] == "0", "Literal zero slogan treated as empty")

      # The config extractor accepts only one direct literal assignment.
      config.write("<?php\n\$mbname = getenv('TITLE');\n")
      check(!adapter.read(issue: report).key?("name"), "Dynamic configuration name accepted")
      config.write("<?php\n\$mbname = 'One';\n\$mbname = 'Two';\n")
      check(!adapter.read(issue: report).key?("name"), "Ambiguous configuration name accepted")
      config.write(<<~'PHP')
        <?php
        $mbname = 'Stock literal';
        include((isset($cachedir) ? $cachedir : dirname(__FILE__)) . '/db_last_error.php');
      PHP
      check(adapter.read(issue: report)["name"] == "Stock literal", "Stock DB error include made literal title unavailable")
      config.unlink
      config.make_symlink(__FILE__)
      check(!adapter.read(issue: report).key?("name"), "Foreign configuration symlink accepted")
      check(issues.all? { |kind, id, reason| kind == "site_settings" && id == 0 && !reason.match?(/PRIVATE-FIXTURE|Private text|DO-NOT-MIGRATE/) }, "Native setting issues disclosed unrelated text")
    end
  end
  check(db.query("SELECT variable,value FROM {prefix}settings ORDER BY variable").rows == original, "Rollback left native settings fixtures")
  check(db.query("SELECT id_member,id_theme,variable,value FROM {prefix}themes ORDER BY id_member,id_theme,variable").rows == original_theme, "Rollback left native theme fixtures")

  # Reduced/duplicate schemas must omit unavailable settings and avoid inserts.
  limited = BoardTransfer::Database.new(connection, "rb_smf_site_limited_")
  check(limited.table_names.empty?, "Choose a fresh reduced test prefix")
  limited.query("CREATE TABLE {prefix}settings (variable VARCHAR(80),value TEXT) ENGINE=InnoDB")
  limited.query("CREATE TABLE {prefix}themes (id_theme INT) ENGINE=InnoDB")
  begin
    limited.query("INSERT INTO {prefix}settings VALUES ('defaultMaxTopics','12'),('DEFAULTMAXTOPICS','19'),('defaultMaxMessages','15')")
    limited = BoardTransfer::Database.new(connection, "rb_smf_site_limited_")
    ENV.delete("MEDIA_ROOT")
    adapter = BoardMove::SmfSiteSettings.new(limited, engine)
    check(adapter.read(issue: report) == { "posts_per_page" => 15 }, "Reduced/duplicate schema invented site values")
    limited.snapshot(write: true, commit: false) do
      adapter.write(fields: { "topics_per_page" => 20, "posts_per_page" => 21, "tagline" => "Missing" }, issue: report)
      rows = limited.query("SELECT variable,value FROM {prefix}settings ORDER BY BINARY variable").rows
      check(rows == [["DEFAULTMAXTOPICS", "19"], ["defaultMaxMessages", "21"], ["defaultMaxTopics", "12"]], "Ambiguous or missing native fields overwritten")
    end
  ensure
    limited.query("DROP TABLE {prefix}themes, {prefix}settings")
  end
  puts "SMF #{version}: site settings, literal configuration, public visibility, inert text, stale/missing rows, clock, bounded replay and rollback passed"
ensure
  ENV["MEDIA_ROOT"] = old_root
  connection.close
end
