#!/usr/bin/env ruby
# Disposable socket-only lab. Use an unpacked stock phpBB3 distribution.
# DISPOSABLE_TEST=yes PREFIX=bbart123abc_ PHPBB_STOCK=/path/to/phpBB3 ruby test/ops/phpbb_artwork.rb phpbb33
require "json"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_artwork"

def check(condition, reason)
  raise reason unless condition
end

def invalid!
  yield
  raise "Expected an invalid artwork operation"
rescue BoardTransfer::Invalid
  nil
end

def php(stock, code, fixture = {})
  output, error, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "allow_url_fopen=0",
    "-d", "error_reporting=8191", "-r", code, stock, stdin_data: JSON.generate(fixture))
  check(status.success?, "Stock phpBB fixture failed: #{error}")
  JSON.parse(output)
end

# Reuse phpBB's own DDL generator, including the 3.1 emotion length migration.
def schema(stock, engine)
  if engine == "phpbb30"
    sql = File.read("#{stock}/install/schemas/mysql_41_schema.sql")
    return %w[icons smilies config topics posts].map do |table|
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
        $upgrade = new \phpbb\db\migration\data\v31x\increase_size_of_emotion(new \phpbb\config\config([]), $db, $tools, $phpbb_root_path, $phpEx, $table_prefix);
        $data['phpbb_smilies']['COLUMNS']['emotion'] = $upgrade->update_schema()['change_columns']['phpbb_smilies']['emotion'];
    } else {
        $data = json_decode(file_get_contents($phpbb_root_path.'install/schemas/schema.json'), true);
    }
    $statements = [];
    foreach (['icons','smilies','config','topics','posts'] as $name) {
        foreach ($tools->sql_create_table('phpbb_'.$name, $data['phpbb_'.$name]) as $sql) $statements[] = trim($sql);
    }
    echo json_encode($statements);
  PHP
end

# Supply actual native rows to the real icon cache and posting editor.
# Smilies go through the legacy parser or modern text formatter data access.
def editor(stock, db, selected)
  rows = %w[icons smilies].to_h do |name|
    result = db.query("SELECT * FROM {prefix}#{name} ORDER BY #{name == "smilies" ? "LENGTH(code) DESC" : "icons_order"}")
    [name, result.rows.map { |values| result.fields.zip(values).to_h }]
  end
  php(stock, <<~'PHP', rows.merge("selected" => selected))
    define('IN_PHPBB', true);
    $phpbb_root_path = $argv[1].'/';
    $phpEx = 'php';
    $table_prefix = 'phpbb_';
    require $phpbb_root_path.'includes/constants.php';
    require $phpbb_root_path.'includes/functions_posting.php';
    $input = json_decode(stream_get_contents(STDIN), true);
    class Rows {
        public $sql_layer = 'mysqli';
        public function get_sql_layer() { return 'mysqli'; }
        public function sql_query($sql) {
            global $input;
            $this->result = $input[strpos($sql, 'phpbb_icons') !== false ? 'icons' : 'smilies'];
            return true;
        }
        public function sql_fetchrow($result) { return array_shift($this->result); }
        public function sql_fetchrowset($result) { return $this->result; }
        public function sql_freeresult($result) {}
    }
    class acm {
        public function get($name) { return false; }
        public function put($name, $value) {}
    }
    class Template {
        public $selected = [];
        public function assign_block_vars($block, $data) {
            if ($block === 'topic_icon' && $data['S_CHECKED']) $this->selected[] = $data;
        }
        public function get_web_root_path() { return './'; }
    }
    $db = new Rows();
    $template = $phpbb_path_helper = new Template();
    $config = ['icons_path' => 'images/icons'];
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
    posting_gen_topic_icons('edit', $input['selected']);
    if (version_compare(PHPBB_VERSION, '3.2', '<')) {
        require $phpbb_root_path.'includes/message_parser.php';
        $parser = (new ReflectionClass('parse_message'))->newInstanceWithoutConstructor();
        $parser->message = ':board: :other:';
        $parser->smilies();
        $smilies = $parser->message;
    } else {
        require $phpbb_root_path.'phpbb/textformatter/data_access.php';
        class FixtureSmilies extends \phpbb\textformatter\data_access {
            function __construct($db) { $this->db = $db; $this->smilies_table = 'phpbb_smilies'; }
        }
        $smilies = array_column((new FixtureSmilies($db))->get_smilies(), 'emotion', 'code');
    }
    echo json_encode([PHPBB_VERSION, $template->selected, $smilies]);
  PHP
end

def seed(db, stock)
  english = File.read("#{stock}/language/en/install.php").scan(/'(SMILIES_[A-Z_]+)'\s*=>\s*'([^']*)'/).to_h
  File.foreach("#{stock}/install/schemas/schema_data.sql") do |sql|
    next unless sql.match?(/\AINSERT INTO phpbb_(?:smilies|icons) /) ||
      sql.match?(/\AINSERT INTO phpbb_config .* VALUES \('(?:icons|smilies)_path',/)
    db.query(sql.sub("phpbb_", "{prefix}").gsub(/\{L_(SMILIES_[A-Z_]+)\}/) { english.fetch($1) })
  end
  %w[post topic].each do |kind|
    columns = db.query(<<~SQL).rows.flatten
      SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE()
      AND table_name='{prefix}#{kind}s' AND is_nullable='NO' AND column_default IS NULL AND extra=''
    SQL
    [11, 12, 13].each do |id|
      attrs = columns.to_h { |name| [name, ""] }
      db.insert("#{kind}s", attrs.merge("#{kind}_id" => id, "icon_id" => id == 13 ? 1 : 0))
    end
  end
end

abort "Use a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes"
socket, prefix = ENV.fetch("DB_SOCKET"), ENV.fetch("PREFIX")
abort "Choose a new bbart prefix and local socket" unless /\Abbart[a-f0-9]{6,20}_\z/.match?(prefix) &&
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
  check(kind == "artwork" && id.is_a?(Integer) && !reason.match?(/Secret|\.gif|\.png|:board:/), "Unsafe artwork issue")
  issues << [id, reason]
end
begin
  schema(stock, engine).each do |sql|
    next if %w[begin commit].include?(sql)
    match = /\A(CREATE|ALTER) TABLE phpbb_(icons|smilies|config|topics|posts)\b/.match(sql)
    check(match && !sql.sub(/;\z/, "").include?(";"), "Unexpected DDL statement #{sql[0, 100].inspect}")
    statement = sql.sub("phpbb_#{match[2]}", "{prefix}#{match[2]}").sub(") CHARACTER SET", ") ENGINE=InnoDB CHARACTER SET")
    db.query(statement)
    created << match[2] if match[1] == "CREATE"
  end
  db.require_transactional!(created)
  codec = BoardMove::PhpbbArtwork
  filename = "rb0123456789abcdef.png"
  alias_file = "rb1234567890abcdef.png"
  icon = { "id" => 501, "kind" => "icon", "label" => "Étoile & lune", "codes" => [], "position" => 97,
    "visible" => true, "forum" => 0, "row" => 0 }
  smile = icon.merge("id" => 502, "kind" => "smiley", "codes" => %w[:board: :other:], "position" => 98, "popup" => true)
  modern = %w[phpbb32 phpbb33].include?(engine)
  db.snapshot(write: true) do
    seed(db, stock)
    adapter = codec.new(db, engine, issue: issue)
    original = adapter.catalog(forums: Set.new).to_a
    check(original.size == 52 && issues.empty?, "Stock catalog incomplete")
    original.each do |fields, path|
      check(BoardMove::ArtworkRecord.validate!(fields) == fields && File.file?("#{stock}/#{path}"), "Unknown stock path")
    end
    check(original.select { |_, path| path == "images/smilies/icon_e_smile.gif" }.map { |f, _| f["codes"].first } ==
      %w[:) :-) :smile:], "Lost stock aliases")
    check(original.include?([icon.merge("label" => "", "position" => 1, "id" => 1), "images/icons/misc/fire.gif"]), "Stock icon mismatch")
    paths = []
    installed = adapter.install(icon, forums: {}, filename: filename, width: 31, height: 23) do |path|
      check(db.query("SELECT COUNT(*) FROM {prefix}icons").rows == [[10]], "Inserted before file staging")
      paths << path
    end
    check(issues.empty? == modern, "Legacy missing label not reported")
    base = adapter.install(smile, forums: {}, filename: alias_file, width: 192, height: 19) { |path| paths << path }
    check(installed == 11 && base == 43 && paths == ["images/icons/#{filename}", "images/smilies/#{alias_file}"], "Staging paths")
    adapter.link(kind: "topic", target: 11, icon: installed)
    adapter.link(kind: "post", target: 11, icon: 1)
    adapter.link(kind: "post", target: 12, icon: installed)
    invalid! { adapter.link(kind: "post", target: 11, icon: installed) }
    invalid! { adapter.link(kind: "post", target: 13, icon: installed) }
    invalid! { adapter.link(kind: "topic", target: 999, icon: installed) }
    invalid! { adapter.link(kind: "topic", target: 12, icon: base) }
    invalid! { adapter.link(kind: "post_id", target: 12, icon: installed) }
    reader = codec.new(db, engine, issue: issue)
    check(reader.links(posts: Set[11, 12], topics: Set[11, 12]).to_a == [
      ["post", 11, 1], ["post", 12, installed], ["topic", 11, installed]
    ], "Icon link scope or topic/post separation")
    after = reader.catalog(forums: Set.new).to_a
    check((original - after).empty?, "Stock definitions changed")
    added = after - original
    check(added.include?([icon.merge("id" => installed, "label" => modern ? icon["label"] : ""), paths.first]), "Icon read-back")
    smile["codes"].each_with_index do |code, offset|
      check(added.include?([smile.merge("id" => base + offset, "codes" => [code]), paths.last]), "Alias read-back")
    end
    version, selected, parsed = editor(stock, db, db.query("SELECT icon_id FROM {prefix}topics WHERE topic_id=11").rows.first.first)
    check(version.start_with?("3.#{engine[-1]}.") && selected.size == 1 && selected.first["ICON_ID"] == installed &&
      selected.first["ICON_IMG"].end_with?(paths.first) && selected.first["ICON_WIDTH"] == 31, "Stock edit selector")
    if modern
      check(parsed.values_at(*smile["codes"]) == [smile["label"]] * 2, "Stock formatter lost aliases")
    else
      check(parsed.scan(alias_file).size == 2, "Stock parser lost aliases")
    end
    rejected = [icon.merge("forum" => 1), icon.merge("label" => "<Secret>"), smile.merge("codes" => [":unique:", ":)"]),
      smile.merge("codes" => [":other:"]), smile.merge("codes" => ["a" * 51]), smile.merge("codes" => ["[Secret]"]),
      smile.except("popup").merge("visible" => false, "codes" => [":private:"])]
    rejected.each do |fields|
      count = issues.size
      result = adapter.install(fields, forums: { 1 => 2 }, filename: "rb2222222222222222.png", width: 20, height: 20) { raise "Unexpected staging" }
      check(result.nil? && issues.size > count, "Unsafe or conflicting artwork")
    end
    check(!adapter.install(icon, forums: {}, filename: filename, width: 17, height: 18) { raise "Path collision" }, "Existing filename")
    oversized = adapter.install(icon, forums: {}, filename: alias_file, width: 192, height: 18) { raise "Wrong column width" }
    check(oversized.nil?, "Signed TINYINT overflow")
    invalid! { adapter.install(icon, forums: {}, filename: "../Secret.png", width: 7, height: 7) { raise "Unexpected staging" } }
    check(reader.catalog(forums: Set.new).to_a == after, "Partial rejected insert")
    db.update("icons", "icons_id", installed, icons_url: "../Secret.gif")
    invalid! { adapter.link(kind: "topic", target: 12, icon: installed) }
    db.update("smilies", "smiley_id", base + 1, code: ":board:")
    unsafe = codec.new(db, engine, issue: issue).catalog(forums: Set.new).to_a
    check(unsafe == original, "Unsafe filename or duplicate alias exported")
    db.query("UPDATE {prefix}config SET config_value='images/Secret' WHERE config_name='icons_path'")
    check(adapter.catalog(forums: Set.new).none? { |f, _| f["kind"] == "icon" }, "Custom directory exported")
    check(!adapter.install(icon, forums: {}, filename: alias_file, width: 16, height: 16) { raise "Unexpected directory" }, "Nonstandard root")
  end
  created.each { |name| check(db.query("SELECT 1 FROM {prefix}#{name} LIMIT 1").rows.empty?, "Rollback failed") }
  db.query("ALTER TABLE {prefix}icons AUTO_INCREMENT=1")
  invalid! do
    db.snapshot(write: true) do
      seed(db, stock)
      db.update("posts", "post_id", 13, icon_id: 11)
      codec.new(db, engine, issue: issue).install(icon, forums: {}, filename: filename, width: 16, height: 16) { |_| }
    end
  end
  check(db.query("SELECT 1 FROM {prefix}icons LIMIT 1").rows.empty?, "Dangling reference reassigned")
  invalid! { codec.new(db, engine, issue: issue).install(icon, forums: {}, filename: filename, width: 16, height: 16) { raise "No transaction" } }
  db.query("ALTER TABLE {prefix}icons ENGINE=MyISAM")
  invalid! do
    db.snapshot(write: true) do
      codec.new(db, engine, issue: issue).install(icon, forums: {}, filename: filename, width: 16, height: 16) { raise "Nontransactional" }
    end
  end
  puts "#{engine}: stock icons, smileys, aliases, post/topic links, stock edit control, omissions and rollback passed"
ensure
  created.reverse_each { |name| db.query("DROP TABLE {prefix}#{name}") }
  connection.close
end
