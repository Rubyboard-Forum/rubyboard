#!/usr/bin/env ruby
# Disposable socket-only lab. TEMPLATE is a synthetic schema, used for DDL
# only. PHPBB_STOCK is the corresponding local unmodified phpBB3 directory.
# DISPOSABLE_TEST=yes PREFIX=bbalert123abc_ TEMPLATE=qa260p31_ PHPBB_STOCK=/path/to/phpBB3 ruby test/ops/phpbb_alert_settings.rb phpbb31
require "json"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/alert_settings"
require_relative "../../lib/board_move/phpbb_alert_settings"
require_relative "../../lib/board_move/native_display"

def check(value, reason)
  raise reason unless value
end

# Test the same account mapping, destination read-back and history merge
# as a private move, without storing a package or key on disk.
def check_return(db, engine, tag, fields)
  accounts = BoardMove::NativeAccounts.new(db, engine, tag)
  id = accounts.add("id" => 77, "name" => "RoundTrip", "time" => 1_700_000_000)
  settings = { "engine" => engine, "alerts" => fields }
  package = [{ "type" => "display", "member" => 77, "settings" => settings }]
  package.define_singleton_method(:approval) { tag + "9" * 52 }
  returned = {}
  package.define_singleton_method(:add) { |kind, member:, settings:| returned[member] = settings if kind == "display" }
  saved = {}
  saved.define_singleton_method(:prepared?) { true }
  saved.define_singleton_method(:save_display) { |member, **data| self[member] = data.transform_keys(&:to_s) }
  display = BoardMove::NativeDisplay.new(db, engine, issue: ->(*) {})
  display.apply(package, accounts: accounts, history: saved)
  check(saved.key?(id), "Missing return data")
  read = lambda do
    returned.clear
    display.export(package, members: Set[id], saved: saved)
    returned.fetch(id).fetch("alerts")
  end
  check(read.call == fields, "Transport and board choices not restored")
  return if engine == "phpbb30"
  db.query("UPDATE {prefix}user_notifications SET notify=1 WHERE user_id=#{id} AND item_type='notification.type.post'")
  changed = read.call
  check(changed == fields.merge("reply" => true, "rules" => fields.fetch("rules").merge("post_board" => 1)),
    "Board edit lost or discarded original transport choices")
end

# Exercise the stock UCP's own subscription resolver over the rows written
# by the bridge. Only the DB and service registry are replaced by fixtures.
def stock_check(root, engine, rows)
  php = <<~'PHP'
    define('IN_PHPBB', true);
    $table_prefix = 'test_';
    $root = $argv[1];
    require $root . '/includes/constants.php';
    $result = [PHPBB_VERSION, NOTIFY_EMAIL, NOTIFY_IM, NOTIFY_BOTH];
    if (version_compare(PHPBB_VERSION, '3.1', '>=')) {
        require $root . '/phpbb/notification/manager.php';
        class FixtureManager extends \phpbb\notification\manager {
            private $rows = [];
            public function __construct($root, $rows) {
                foreach ($rows as $row) {
                    $this->rows[$row['item_type']][] = $row;
                }
                if (!method_exists($this, 'get_default_methods')) return;
                foreach (['method_interface','base','messenger_base','email','jabber','board'] as $name) {
                    require $root . '/phpbb/notification/method/' . $name . '.php';
                }
                foreach (['email','jabber','board'] as $name) {
                    $class = new ReflectionClass('phpbb\\notification\\method\\' . $name);
                    $method = $class->newInstanceWithoutConstructor();
                    if ($name === 'board') {
                        $property = $class->getProperty('config');
                        $property->setValue($method, ['allow_board_notifications' => true]);
                    }
                    $this->notification_methods[] = $method;
                }
            }
            public function get_subscription_types() {
                return [['notification.type.post'=>[], 'notification.type.topic'=>[],
                    'notification.type.quote'=>[], 'notification.type.pm'=>[], 'moderation_queue'=>[]]];
            }
            protected function get_user_notifications($user_id) { return $this->rows; }
        }
        $resolver = new FixtureManager($root, json_decode(stream_get_contents(STDIN), true));
        $result[] = $resolver->get_global_subscriptions(20);
    }
    echo json_encode($result);
  PHP
  out, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "allow_url_fopen=0", "-d", "error_reporting=8191",
    "-r", php, root, stdin_data: JSON.generate(rows))
  check(status.success?, "Stock phpBB UCP resolver failed: #{err}")
  version, email, jabber, both, subscriptions = JSON.parse(out)
  check(version.start_with?("3.#{engine[-1]}.") && [email, jabber, both] == [0, 1, 2], "Wrong stock profile")
  return unless subscriptions
  board = engine == "phpbb31" ? "" : "notification.method.board"
  check(subscriptions == { "notification.type.topic" => [board], "notification.type.pm" => [board] },
    "Unexpected delivery channels or board notification preferences")
end

engine = ARGV.fetch(0)
suffix = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb" }.fetch(engine)
prefix, socket, template = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET"), ENV.fetch("TEMPLATE")
stock = File.realpath(ENV.fetch("PHPBB_STOCK"))
abort "Use a fresh disposable phpBB alert prefix and synthetic template" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Abbalert[a-f0-9]{6,20}_\z/.match?(prefix) && /\Aqa[0-9]+#{suffix}_\z/.match?(template) &&
  socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?
created, issues = [], []
codec = BoardMove::PhpbbAlertSettings
tag = "abcdef654321"
legacy = engine == "phpbb30"
method = engine == "phpbb31" ? "" : "notification.method.board"
issue = lambda do |kind, id, reason|
  check(kind == "alerts" && id.is_a?(Integer) && !reason.match?(/Secret|@example|#{tag}/), "Unsafe issue")
  issues << [id, reason]
end
begin
  db.query("CREATE TABLE {prefix}users LIKE #{template}users")
  created << "users"
  db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
  unless legacy
    length = engine == "phpbb31" ? 255 : 165
    unique = engine == "phpbb31" ? "" : ", UNIQUE KEY itm_usr_mthd (item_type,item_id,user_id,method)"
    db.query(<<~SQL)
      CREATE TABLE {prefix}user_notifications (
        item_type VARCHAR(#{length}) NOT NULL DEFAULT '', item_id INT UNSIGNED NOT NULL DEFAULT 0,
        user_id INT UNSIGNED NOT NULL DEFAULT 0, method VARCHAR(#{length}) NOT NULL DEFAULT '',
        notify TINYINT UNSIGNED NOT NULL DEFAULT 1 #{unique}
      ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3
    SQL
    created << "user_notifications"
  end
  db.require_transactional!(created)
  check(!codec.valid_rules?("fake", {}) && codec.valid_rules?(engine, { "user_notify_type" => 2 }), "Rule profile")
  [{ "user_notify" => 2 }, { "user_notify_type" => 3 }, { "user_notify_pm" => 0.0 },
    { "user_allow_massemail" => true }, { "user_jabber" => 0 }, { "mention_board" => 1 },
    { :user_notify => 1 }, { "post_email" => -1 }, { "report_post_board" => 1 }, nil, []].each do |bad|
    check(!codec.valid_rules?(engine, bad), "Unexpected accepted rule")
  end
  check(codec.valid_rules?(engine, { "forum_board" => 1 }) == (engine == "phpbb33"), "Wrong forum support")
  check(codec.valid_rules?(engine, { "post_email" => 0 }) == !legacy, "Wrong notification support")

  db.snapshot(write: true) do
    accounts = BoardMove::NativeAccounts.new(db, engine, tag)
    ids = (1..15).map do |n|
      accounts.add("id" => n, "name" => "Person#{n}", "time" => 1_700_000_000)
    end
    source, target, existing, active, bot, bad, other, stale, clean, excluded, visited, changed, gone, portable, reused = ids
    db.update("users", "user_id", source, user_type: 0, user_notify: 1, user_notify_type: 2,
      user_notify_pm: 1, user_allow_massemail: 1)
    db.update("users", "user_id", active, user_type: 0)
    db.update("users", "user_id", bot, user_type: 2)
    db.update("users", "user_id", stale, user_email: "old@example.invalid")
    db.update("users", "user_id", visited, user_lastvisit: 55)
    db.update("users", "user_id", changed, user_notify: 1)
    db.update("users", "user_id", bad, user_notify_type: 4, user_notify_pm: 2)
    db.query("DELETE FROM {prefix}users WHERE user_id=#{gone}")
    expected = { "user_notify" => 1, "user_notify_type" => 2, "user_notify_pm" => 1, "user_allow_massemail" => 1 }
    unless legacy
      add = lambda do |id, type, transport, flag, item = 0|
        db.insert("user_notifications", user_id: id, item_type: type, item_id: item, method: transport, notify: flag)
      end
      add.call(source, "notification.type.post", method, 0)
      add.call(source, "notification.type.topic", method, 1)
      add.call(source, "notification.type.quote", method, 0)
      add.call(source, "moderation_queue", method, 0)
      add.call(source, "notification.type.post", "notification.method.email", 1)
      add.call(source, "notification.type.needs_approval", "notification.method.jabber", 1)
      add.call(source, "notification.type.pm", "notification.method.email", 0)
      expected.merge!("post_board" => 0, "topic_board" => 1, "quote_board" => 0, "moderation_queue_board" => 0,
        "post_email" => 1, "needs_approval_jabber" => 1, "pm_email" => 0)
      if engine == "phpbb33"
        add.call(source, "notification.type.forum", method, 0)
        expected["forum_board"] = 0
      end
      add.call(bad, "notification.type.post", method, 2)
      add.call(bad, "notification.type.topic", method, 1, 22)
      add.call(bad, "notification.type.topic", "Secret.extension", 1)
      add.call(bad, "Secret.extension", method, 1)
      add.call(bad, "notification.type.quote", engine == "phpbb31" ? "notification.method.board" : "", 1)
      add.call(excluded, "Secret.extension", method, 1)
      add.call(bot, "notification.type.post", method, 1)
      add.call(existing, "notification.type.topic", "notification.method.email", 1, 35)
      if engine == "phpbb31"
        [1, 0].each { |flag| add.call(bad, "notification.type.topic", method, flag) }
      end
    end
    adapter = codec.new(db, engine, tag: tag)
    selected = adapter.read(members: Set[source, clean, bot, gone, bad], issue: issue).to_h
    check(selected.keys.sort == [source, bad, clean].sort && issues.map(&:first).uniq == [bad], "Member scope or bad choices")
    fields = selected.fetch(source)
    expected_fields = { "engine" => engine, "rules" => expected }
    expected_fields.merge!("reply" => false, "new_topic" => true) unless legacy
    check(fields == expected_fields && BoardMove::AlertSettings.valid?(fields), "Incorrect source notification mapping")
    check(selected[bad]["rules"] == { "user_notify" => 0, "user_allow_massemail" => 0 }, "Invalid choices retained")
    check(selected[clean].keys.sort == %w[engine rules], "Unchosen defaults invented")
    before = db.query("SELECT * FROM {prefix}users ORDER BY user_id").rows
    before_options = db.query("SELECT * FROM {prefix}user_notifications ORDER BY user_id,item_type,method").rows unless legacy
    issues.clear
    check(adapter.write(member: target, fields: fields, issue: issue) && issues.any?, "Missing transport warning")
    check(!adapter.write(member: target, fields: fields, issue: issue), "Duplicate installation")
    [active, bot, stale, gone, visited, changed, *([existing] unless legacy)].each do |id|
      check(!adapter.write(member: id, fields: fields, issue: issue), "Unverified or configured member changed")
    end
    check(!codec.new(db, engine, tag: "0" * 12).write(member: other, fields: fields, issue: issue), "Stale import tag")
    check(!codec.new(db, engine).write(member: other, fields: fields, issue: issue), "Unverified import tag")
    check(!adapter.write(member: other, fields: fields.merge("reply" => 1), issue: issue), "Non-boolean enabled")
    check(!adapter.write(member: other, fields: fields.merge("rules" => { "user_type" => 1 }), issue: issue), "Unknown setting enabled")
    switches = { "engine" => "rubyboard", "rules" => {}, "reply" => true, "new_topic" => false, "mention" => true }
    check(adapter.write(member: portable, fields: switches, issue: issue), "Portable fields rejected")
    check(adapter.write(member: reused, fields: fields.merge("reply" => true), issue: issue), "Changed switch rejected")
    check(db.query("SELECT * FROM {prefix}users ORDER BY user_id").rows == before, "Member transport or account mutated")
    rows = []
    unless legacy
      untouched = db.query("SELECT * FROM {prefix}user_notifications WHERE user_id NOT IN (#{target},#{portable},#{reused}) ORDER BY user_id,item_type,method").rows
      check(untouched == before_options, "Existing rows overwritten")
      result = db.query("SELECT item_type,method,notify,item_id FROM {prefix}user_notifications WHERE user_id=#{target}")
      rows = result.rows.map { |values| result.fields.zip(values).to_h }
      check(rows.all? { |record| record["method"] == method && record["item_id"] == 0 }, "Enabled a transport")
      actual = adapter.read(members: Set[target, portable, reused], issue: issue).to_h
      check(actual[target]["rules"].except(*codec::USER_SETTINGS) == expected.select { |key, _| key.end_with?("_board") }, "In-app choices lost")
      check(actual[portable].except("engine", "rules") == switches.slice("reply", "new_topic"), "Portable choices lost")
      check(actual[reused].fetch("reply"), "Stale native rule overrode current preference")
    end
    stock_check(stock, engine, rows)
    check_return(db, engine, tag, fields)
  end
  created.each { |table| check(db.query("SELECT 1 FROM {prefix}#{table} LIMIT 1").rows.empty?, "Rollback failed") }
  unless legacy
    db.query("ALTER TABLE {prefix}user_notifications ENGINE=MyISAM")
    begin
      db.snapshot(write: true) do
        codec.new(db, engine, tag: tag).write(member: 20, fields: { "engine" => "rubyboard", "rules" => {}, "reply" => true }, issue: issue)
      end
      raise "Nontransactional destination accepted"
    rescue BoardTransfer::Invalid
      # InnoDB is required even if every other table is transactional.
    end
    db.query("DROP TABLE {prefix}user_notifications")
    created.delete("user_notifications")
  end
  db.query("ALTER TABLE {prefix}users DROP COLUMN user_notify_type")
  db.snapshot(write: true) do
    accounts = BoardMove::NativeAccounts.new(db, engine, tag)
    id = accounts.add("id" => 30, "name" => "Limited", "time" => 1_700_000_000)
    adapter = codec.new(db, engine, tag: tag)
    issues.clear
    row = adapter.read(members: Set[id], issue: issue).to_h.fetch(id)
    check(!row["rules"].key?("user_notify_type") && issues.any?, "Missing setting fabricated")
    check(!adapter.write(member: id, fields: row, issue: issue), "Reduced schema accepted writes")
  end
  puts "#{engine}: explicit transport and board choices, stock UCP, unsafe rows, fresh identity and rollback passed"
ensure
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
