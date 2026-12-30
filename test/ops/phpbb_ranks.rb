#!/usr/bin/env ruby
# Disposable socket-only lab. Use an unpacked stock phpBB3 distribution.
# DISPOSABLE_TEST=yes PREFIX=bbrank123abc_ PHPBB_STOCK=/path/to/phpBB3 ruby test/ops/phpbb_ranks.rb phpbb33
require "json"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/phpbb_ranks"

def check(condition, reason)
  raise reason unless condition
end

def invalid!
  yield
  raise "Expected an invalid rank operation"
rescue BoardTransfer::Invalid
  nil
end

def php(stock, code, fixture = {})
  output, error, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "allow_url_fopen=0",
    "-d", "error_reporting=8191", "-r", code, stock, stdin_data: JSON.generate(fixture))
  check(status.success?, "Stock phpBB fixture failed: #{error}")
  JSON.parse(output)
end

# Reuse phpBB's own DDL generator, without connecting PHP to the lab.
def schema(stock, engine)
  if engine == "phpbb30"
    sql = File.read("#{stock}/install/schemas/mysql_41_schema.sql")
    return %w[ranks groups users].map do |table|
      sql[/CREATE TABLE phpbb_#{table} \(.*?\) CHARACTER SET [^;]+/m]
    end
  end
  php(stock, <<~'PHP')
    define('IN_PHPBB', true);
    $phpbb_root_path = $argv[1].'/';
    $phpEx = 'php';
    $table_prefix = 'phpbb_';
    require $phpbb_root_path.'includes/constants.php';
    require $phpbb_root_path.'vendor/autoload.php';
    spl_autoload_register(function($class) use ($phpbb_root_path) {
        $file = $phpbb_root_path.str_replace('\\','/',$class).'.php';
        if (is_file($file)) require $file;
    });
    if (class_exists('phpbb\\db\\tools\\tools')) {
        class SchemaTools extends \phpbb\db\tools\tools { function sql_table_exists($name) { return false; } }
    } else {
        class SchemaTools extends \phpbb\db\tools { function sql_table_exists($name) { return false; } }
    }
    $db = new \phpbb\db\driver\mysqli();
    $tools = new SchemaTools($db, true);
    if (version_compare(PHPBB_VERSION, '3.2', '<')) {
        $base = new \phpbb\db\migration\data\v30x\release_3_0_0(new \phpbb\config\config([]), $db, $tools, $phpbb_root_path, $phpEx, $table_prefix);
        $data = $base->update_schema()['add_tables'];
        unset($data["phpbb_users"]["COLUMNS"]["user_occ"], $data["phpbb_users"]["COLUMNS"]["user_interests"]);
    } else {
        $data = json_decode(file_get_contents($phpbb_root_path.'install/schemas/schema.json'), true);
    }
    $statements = [];
    foreach (["ranks","groups","users"] as $name) {
        foreach ($tools->sql_create_table('phpbb_'.$name, $data['phpbb_'.$name]) as $sql) $statements[] = trim($sql);
    }
    echo json_encode($statements);
  PHP
end

# The only fixture is the DB result, in the order requested by the
# native cache. Both the cache builder and profile lookup are stock PHP.
def stock_titles(stock, db, candidates)
  ranks = db.query("SELECT * FROM {prefix}ranks ORDER BY rank_min DESC")
  rows = ranks.rows.map { |values| ranks.fields.zip(values).to_h }
  php(stock, <<~'PHP', [rows, candidates])
    define('IN_PHPBB', true);
    $phpbb_root_path = $argv[1].'/';
    $phpEx = 'php';
    $table_prefix = 'phpbb_';
    require $phpbb_root_path.'includes/constants.php';
    require $phpbb_root_path.'includes/functions_display.php';
    $input = json_decode(stream_get_contents(STDIN), true);
    class Rows {
        function sql_query($sql) {
            global $input;
            if (strpos($sql, 'ORDER BY rank_min DESC') === false) throw new Exception('Unexpected rank query');
            $this->result = $input[0];
            return true;
        }
        function sql_fetchrow($result) { return array_shift($this->result); }
        function sql_freeresult($result) {}
        function trigger_event($event, $vars) { return $vars; }
        function update_web_root_path($path) { return $path; }
    }
    class acm {
        function get($name) { return false; }
        function put($name, $value) {}
    }
    $db = $phpbb_path_helper = $phpbb_dispatcher = new Rows();
    $config = ['ranks_path' => 'images/ranks'];
    if (version_compare(PHPBB_VERSION, '3.1', '<')) {
        require $phpbb_root_path.'includes/cache.php';
        $cache = new cache();
    } else {
        require $phpbb_root_path.'phpbb/cache/service.php';
        class FixtureCache extends \phpbb\cache\service {
            function __construct($db) { $this->driver = new acm(); $this->db = $db; }
        }
        $cache = new FixtureCache($db);
    }
    $result = [PHPBB_VERSION];
    foreach ($input[1] as list($rank, $count)) {
        if (function_exists('phpbb_get_user_rank')) {
            $data = phpbb_get_user_rank(['user_rank' => $rank], $count);
            $result[] = $data['title'];
        } else {
            $title = $image = $path = null;
            get_user_rank($rank, $count, $title, $image, $path);
            $result[] = $title;
        }
    }
    echo json_encode($result);
  PHP
end

abort "Use a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes"
socket, prefix = ENV.fetch("DB_SOCKET"), ENV.fetch("PREFIX")
abort "Choose a new bbrank prefix and local socket" unless /\Abbrank[a-f0-9]{6,20}_\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
engine = ARGV.fetch(0)
abort "Expected phpBB profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
stock = File.realpath(ENV.fetch("PHPBB_STOCK"))
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?
created, issues = [], []
issue = lambda do |kind, id, reason|
  check(kind == "rank" && id.is_a?(Integer) && !reason.match?(/Secret|@example|\.png|Veteran/), "Unsafe rank issue")
  issues << [id, reason]
end
codec = BoardMove::PhpbbRanks
tag = "abcdefabcdef"
special = { "id" => 6, "label" => "Équipe & amis", "minimum" => nil, "stars" => 0, "image" => "" }
begin
  schema(stock, engine).each do |sql|
    next if %w[begin commit].include?(sql)
    match = /\A(CREATE|ALTER) TABLE phpbb_(ranks|groups|users)\b/.match(sql)
    check(match && !sql.sub(/;\z/, "").include?(";"), "Unexpected DDL statement")
    statement = sql.sub("phpbb_#{match[2]}", "{prefix}#{match[2]}").sub(") CHARACTER SET", ") ENGINE=InnoDB CHARACTER SET")
    db.query(statement)
    created << match[2] if match[1] == "CREATE"
  end
  db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
  db.require_transactional!(created)
  db.snapshot(write: true) do
    accounts = BoardMove::NativeAccounts.new(db, engine, tag)
    ids = (1..11).map { |n| accounts.add("id" => n, "name" => "Reader#{n}", "time" => 1_700_000_000) }
    first, active, seen, stale, existing, omitted, old, guest, invalid, untouched, manual = ids
    db.insert("ranks", rank_title: "Site Admin", rank_min: 0, rank_special: 1, rank_image: "")
    db.insert("ranks", rank_title: "Starter", rank_min: 0, rank_special: 0, rank_image: "stars/first.png")
    db.insert("ranks", rank_title: "Secret &lt;tag&gt;", rank_min: 20, rank_special: 0, rank_image: "")
    db.insert("ranks", rank_title: "Regular", rank_min: 10, rank_special: 0, rank_image: "../Secret.png")
    db.insert("groups", group_name: "Synthetic", group_desc: "", group_rank: 1)
    db.update("users", "user_id", active, user_type: 0)
    db.update("users", "user_id", seen, user_lastvisit: 45)
    db.update("users", "user_id", stale, user_email: "old@example.invalid")
    db.update("users", "user_id", existing, user_rank: 1)
    db.update("users", "user_id", omitted, user_rank: 1)
    db.update("users", "user_id", old, user_rank: 2)
    db.update("users", "user_id", guest, user_type: 2, user_rank: 1)
    db.update("users", "user_id", invalid, user_rank: 9999)
    db.update("users", "user_id", manual, user_type: 3, user_rank: 1)
    adapter = codec.new(db, engine, issue: issue, tag: tag)
    included = Set[*ids, *(100..400)] - [omitted]
    entries = adapter.catalog(members: included).to_a
    check(entries.map { |row| row["id"] } == [1, 2, 4], "Invalid source labels or ranks")
    check(entries.first == special.merge("id" => 1, "label" => "Site Admin"), "Special rank import")
    check(entries[1] == special.merge("id" => 2, "label" => "Starter", "image" => "stars/first.png", "minimum" => 0), "Automatic threshold")
    check(entries.last["image"].empty? && issues.map(&:first) == [3, 4], "Invalid image omission")
    check(adapter.assignments(members: included).to_a == [[existing, 1], [manual, 1]], "Assignment scope or special titles")
    check(issues.last(2).map(&:first) == [old, invalid], "Dangling or automatic membership not reported")
    before = db.query("SELECT * FROM {prefix}users ORDER BY user_id").rows
    original = db.query("SELECT * FROM {prefix}ranks ORDER BY rank_id").rows
    groups = db.query("SELECT * FROM {prefix}groups").rows
    check(adapter.install(entries.first) == 1 && adapter.install(entries[1]) == 2, "Exact existing ranks not reused")
    check(!adapter.install(special.merge("label" => "site admin")), "Case collision")
    check(!adapter.install(special.merge("label" => "Changed", "minimum" => 10)), "Threshold collision")
    check(!adapter.install(special.merge("label" => "[b]Secret[/b]")), "Markup installed")
    check(!adapter.install(special.merge("label" => "&" * 100)), "Escaped storage overflow")
    check(!adapter.install(special.merge("minimum" => 2**31 - 1)), "Threshold storage overflow")
    check(!adapter.install(special.merge("stars" => 300)), "Invalid star count")
    auto = adapter.install(special.merge("label" => "Veteran", "minimum" => 100, "stars" => 3, "image" => "badge.png"))
    title = adapter.install(special)
    check(auto == 5 && title == 6 && adapter.install(special) == title, "New or reused rank")
    check(db.query("SELECT rank_image FROM {prefix}ranks WHERE rank_id=#{auto}").rows == [[""]], "Unverified image enabled")
    check(db.query("SELECT * FROM {prefix}ranks ORDER BY rank_id").rows.first(4) == original, "Existing rank changed")
    [active, seen, stale, existing, manual, guest, 9999].each do |member|
      check(!adapter.assign(member: member, rank: title), "Assigned a non-imported or occupied member")
    end
    check(!adapter.assign(member: untouched, rank: auto), "Explicit automatic rank assigned")
    wrong = codec.new(db, engine, issue: issue, tag: "123456789012")
    check(wrong.install(special) == title && !wrong.assign(member: first, rank: title), "Wrong package identity")
    check(adapter.assign(member: first, rank: title), "Failed special assignment")
    check(!adapter.assign(member: first, rank: 1), "Existing assignment overwritten")
    result = db.query("SELECT * FROM {prefix}users ORDER BY user_id")
    before.first[result.fields.index("user_rank")] = title
    check(result.rows == before && db.query("SELECT * FROM {prefix}groups").rows == groups, "Account or group side effects")
    titles = stock_titles(stock, db, [[0, 0], [0, 9], [0, 10], [0, 100], [title, 1000], [1, 300]])
    check(titles.shift.start_with?("3.#{engine[-1]}."), "Wrong phpBB profile")
    check(titles == ["Starter", "Starter", "Regular", "Veteran", "Équipe &amp; amis", "Site Admin"], "Stock renderer disagrees")
    reader = codec.new(db, engine, issue: issue)
    check(reader.catalog(members: included).to_a.last == special, "Escaping changed rank on return")
    check(reader.assignments(members: included).to_h.fetch(first) == title, "Missing title on return")
    db.update("ranks", "rank_id", title, rank_title: "Changed")
    check(!adapter.assign(member: untouched, rank: title), "Changed rank assigned")
    db.insert("ranks", rank_title: "Another", rank_min: 10, rank_special: 0, rank_image: "")
    check(!codec.new(db, engine, issue: issue).install(entries.last), "Ambiguous threshold reused")
    check(reader.catalog(members: included).none? { |row| row["minimum"] == 10 }, "Ambiguous ladder exported")
  end
  created.each { |name| check(db.query("SELECT 1 FROM {prefix}#{name} LIMIT 1").rows.empty?, "Rollback failed") }
  invalid! { codec.new(db, engine, issue: issue).install(special) }
  db.query("ALTER TABLE {prefix}ranks AUTO_INCREMENT=1")
  invalid! do
    db.snapshot(write: true) do
      db.insert("groups", group_name: "Stale", group_desc: "", group_rank: 1)
      codec.new(db, engine, issue: issue).install(special)
    end
  end
  db.query("ALTER TABLE {prefix}ranks ENGINE=MyISAM")
  invalid! { db.snapshot(write: true) { codec.new(db, engine, issue: issue).install(special) } }
  db.query("ALTER TABLE {prefix}ranks DROP COLUMN rank_image")
  check(codec.new(db, engine, issue: issue).catalog(members: Set.new).to_a.empty?, "Unsupported schema exported")
  puts "#{engine}: stock rank cache and display, thresholds, titles, assignments, collision and rollback checks passed"
ensure
  created.reverse_each { |name| db.query("DROP TABLE {prefix}#{name}") }
  connection.close
end
