#!/usr/bin/env ruby
# Use a private lab socket, an unused PREFIX and an unpacked stock MyBB 1.8
# tree (MYBB_STOCK). Only new synthetic tables are created. No user files.
# DISPOSABLE_TEST=yes PREFIX=mybbalert<unused>_ ruby test/ops/mybb_alert_settings.rb mybb18
require "json"
require "open3"
require "pathname"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/mybb_alert_settings"

abort "Choose a disposable MyBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated mybbalert prefix and local socket" unless /\Amybbalert[a-z0-9]{1,12}_\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
stock = Pathname.new(ENV.fetch("MYBB_STOCK")).realpath
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
abort "Use a fresh prefix" unless BoardTransfer::Database.new(connection, prefix).table_names.empty?
source, target, reduced, unverified, bare, myisam = %w[src dst mini unverified bare nontransactional].map do |name|
  BoardTransfer::Database.new(connection, "#{prefix}#{name}_")
end
created = []
codec = BoardMove::MybbAlertSettings
engine = "mybb18"
tag = "a" * 12
issues = []
issue = lambda do |kind, id, reason|
  raise "Unsafe issue" unless kind == "alerts" && id.is_a?(Integer) && !reason.match?(/Secret|@example|#{tag}/)
  issues << [id, reason]
end

def row(db, id)
  result = db.query("SELECT * FROM {prefix}users WHERE uid=#{id}")
  result.fields.zip(result.rows.fetch(0)).to_h
end

def add_user(db, id, **fields)
  db.insert("users", { uid: id, username: "Synthetic#{id}", password: "SyntheticSecret", email: "u#{id}@example.invalid",
    signature: "", buddylist: "", ignorelist: "", pmfolders: "", notepad: "", usernotes: "", usergroup: 2,
    invisible: 1, hideemail: 1, receivepms: 1, buddyrequestsauto: 1 }.merge(fields))
end

def check_stock(stock)
  php = <<~'PHP'
    error_reporting(0);
    require $argv[1];
    $mybb = (object) [];
    $methods = [];
    foreach ([0, 1, 2, 3] as $choice) {
      $mybb->user = ['uid' => 42, 'subscriptionmethod' => $choice];
      $methods[] = get_subscription_method();
    }
    echo json_encode($methods);
  PHP
  out, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "allow_url_fopen=0", "-r", php,
    stock.join("inc/functions.php").to_s)
  raise "MyBB subscription method check failed: #{err}" unless status.success? && JSON.parse(out) == ["", "none", "email", "pm"]
  pm = stock.join("inc/datahandlers/pm.php").read
  global = stock.join("global.php").read
  massmail = stock.join("inc/functions_massmail.php").read
  account = stock.join("usercp.php").read
  raise "Unexpected stock preference semantics" unless pm.include?(%q{$recipient['pmnotify'] == 1}) &&
    pm.include?(%q{$recipient['pmnotice'] == 1}) && global.include?(%q{$mybb->user['pmnotice'] == 2}) &&
    massmail.include?("u.allownotices=1") && account.include?(%q{'receivepms' => (int)$user['buddyrequestspm']})
end

begin
  ddl = stock.join("install/resources/mysql_db_tables.php").read[/CREATE TABLE mybb_users \(.*?\n\) ENGINE=MyISAM/m]
  abort "Missing stock MyBB users table" unless ddl
  [[source, "InnoDB"], [target, "InnoDB"], [myisam, "MyISAM"]].each do |db, storage|
    db.query(ddl.sub("mybb_users", "{prefix}users").sub("MyISAM", storage))
    created << db
  end
  reduced.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, usergroup INT DEFAULT 7,
    email VARCHAR(220), pmnotice TINYINT DEFAULT 0, subscriptionmethod TINYINT DEFAULT 0) ENGINE=InnoDB")
  created << reduced
  unverified.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, pmnotify TINYINT DEFAULT 0) ENGINE=InnoDB")
  created << unverified
  bare.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, pmnotice VARCHAR(5)) ENGINE=InnoDB")
  created << bare
  absent = BoardTransfer::Database.new(connection, "#{prefix}absent_")
  check_stock(stock)

  source_rules = {
    1 => { "allownotices" => 1, "subscriptionmethod" => 2, "pmnotice" => 2, "pmnotify" => 1, "buddyrequestspm" => 0 },
    2 => { "allownotices" => 0, "subscriptionmethod" => 3, "pmnotice" => 1, "pmnotify" => 0, "buddyrequestspm" => 1 },
    3 => { "allownotices" => 0, "subscriptionmethod" => 1, "pmnotice" => 0, "pmnotify" => 0, "buddyrequestspm" => 0 },
    4 => { "allownotices" => 0, "subscriptionmethod" => 0, "pmnotice" => 0, "pmnotify" => 1, "buddyrequestspm" => 1 },
    251 => { "allownotices" => 1, "subscriptionmethod" => 3, "pmnotice" => 2, "pmnotify" => 1, "buddyrequestspm" => 1 }
  }
  source_rules.each { |id, rules| add_user(source, id, **rules.transform_keys(&:to_sym)) }
  add_user(source, 5, pmnotify: 7, pmnotice: -1, subscriptionmethod: 4, allownotices: 2, buddyrequestspm: 1)
  add_user(source, 261, pmnotify: 1, allownotices: 1)
  selected = Set.new(1..260)
  reader = codec.new(source, engine)
  output = source.snapshot { reader.read(members: selected, issue: issue).to_h }
  expected_source = source_rules.merge(5 => { "buddyrequestspm" => 1 }).transform_values { |rules| { "engine" => engine, "rules" => rules } }
  raise "Incorrect or excessive read" unless output == expected_source && issues.map(&:first) == [5, 5, 5, 5]
  raise "Mapped nonexistent generic alerts" unless output.values.all? { |fields| fields.keys.sort == %w[engine rules] }
  raise "Invalid native rules" unless output.values.all? { |fields| codec.valid_rules?(engine, fields.fetch("rules")) }
  invalid = [nil, [], { "pmnotify" => true }, { "pmnotice" => 1.0 }, { "subscriptionmethod" => 4 },
    { "buddyrequestspm" => -1 }, { "allownotices" => "1" }, { "usergroup" => 4 }, { pmnotice: 1 }, { "email" => 0 }]
  raise "Accepted invalid rule structure" if invalid.any? { |rules| codec.valid_rules?(engine, rules) }
  raise "Accepted foreign native rules" if codec.valid_rules?("phpbb33", source_rules[1])

  ids = {}
  accounts = BoardMove::NativeAccounts.new(target, engine, tag + "f" * 52)
  source_rules.each_key do |id|
    ids[id] = accounts.add("id" => id, "name" => "Transfer#{id}", "time" => 123, "status" => "member")
  end
  [301, 302, 303, 304, 305, 306, 307].each do |id|
    ids[id] = accounts.add("id" => id, "name" => "Transfer#{id}", "time" => 123, "status" => "member")
  end
  add_user(target, 901, usergroup: 7)
  target.update("users", "uid", ids[302], usergroup: 2)
  target.update("users", "uid", ids[303], email: "rb-#{'b' * 12}-303@example.invalid")
  target.update("users", "uid", ids[304], lastactive: 123)
  target.update("users", "uid", ids[305], pmnotice: 1)
  before = ids.transform_values { |id| row(target, id) }
  ordinary_member = row(target, 901)

  issues.clear
  fields = output.fetch(1)
  writer = codec.new(target, engine, tag: tag)
  target.snapshot(write: true) do
    raise "Preview write failed" unless writer.write(member: ids[1], fields: fields, issue: issue)
    changed = row(target, ids[1])
    raise "Unsafe preview delivery" unless changed.values_at(*codec::RULES.keys) == [0, 1, 1, 0, 0]
  end
  raise "Preview left changes" unless row(target, ids[1]) == before[1]
  writer = codec.new(target, engine, tag: tag)
  issues.clear
  target.snapshot(write: true, commit: true) do
    source_rules.each_key do |source_id|
      raise "Fresh account alert write failed" unless writer.write(member: ids.fetch(source_id), fields: output.fetch(source_id), issue: issue)
    end
    foreign = { "engine" => "rubyboard", "rules" => {}, "reply" => false, "new_topic" => true, "mention" => false }
    raise "Foreign preference handling failed" unless writer.write(member: ids[301], fields: foreign, issue: issue)
    [901, *ids.values_at(302, 303, 304, 305)].each do |id|
      raise "Existing member settings overwritten" if writer.write(member: id, fields: fields, issue: issue)
    end
    raise "Duplicate write accepted" if writer.write(member: ids[3], fields: fields, issue: issue)
    raise "Missing member write accepted" if writer.write(member: 9999, fields: fields, issue: issue)
    raise "Invalid field accepted" if writer.write(member: ids[306], fields: fields.merge("password" => "SyntheticSecret"), issue: issue)
    raise "Invalid rule accepted" if writer.write(member: ids[306], fields: fields.merge("rules" => { "pmnotify" => true }), issue: issue)
    raise "Foreign native rules accepted" if writer.write(member: ids[306], fields: fields.merge("engine" => "phpbb33"), issue: issue)
    raise "Bad tag accepted" if codec.new(target, engine, tag: "b" * 12).write(member: ids[306], fields: fields, issue: issue)
    raise "Missing tag accepted" if codec.new(target, engine).write(member: ids[307], fields: fields, issue: issue)
  end
  expected_write = {
    1 => [0, 1, 1, 0, 0], 2 => [0, 3, 1, 0, 1], 3 => [0, 1, 0, 0, 0], 4 => [0, 0, 0, 0, 1],
    251 => [0, 3, 1, 0, 1]
  }
  expected_write.each do |source_id, expected|
    written = row(target, ids[source_id])
    raise "Incorrect safe MyBB settings" unless written.values_at(*codec::RULES.keys) == expected
    raise "Changed unrelated member fields" unless written.except(*codec::RULES.keys) == before[source_id].except(*codec::RULES.keys)
  end
  (301..307).each { |id| raise "Changed unsupported or existing account" unless row(target, ids[id]) == before[id] }
  raise "Changed unrelated existing member" unless row(target, 901) == ordinary_member
  raise "Missing omission explanation" unless issues.any? { |id, reason| id == ids[1] && reason.include?("allownotices") } &&
    issues.any? { |id, reason| id == ids[301] && reason.include?("reply") }
  readback = target.snapshot { writer.read(members: expected_write.keys.map { |id| ids[id] }.to_set, issue: issue).to_h }
  expected_write.each do |source_id, expected|
    raise "Readback disagrees" unless readback.fetch(ids[source_id]).fetch("rules").values_at(*codec::RULES.keys) == expected
  end

  reduced.insert("users", uid: 42, email: "rb-#{tag}-1@example.invalid")
  unverified.insert("users", uid: 42)
  bare.insert("users", uid: 42, pmnotice: "1")
  mini = codec.new(reduced, engine, tag: tag)
  settings = mini.read(members: Set[42], issue: issue).to_h
  raise "Reduced source invented settings" unless settings == { 42 => { "engine" => engine, "rules" => { "pmnotice" => 0, "subscriptionmethod" => 0 } } }
  raise "Missing source generated data" unless [bare, absent].all? do |db|
    codec.new(db, engine).read(members: Set[42], issue: issue).to_a.empty?
  end
  reduced.snapshot(write: true, commit: true) { mini.write(member: 42, fields: output[2], issue: issue) }
  raise "Reduced target enabled unverifiable mail transport" unless row(reduced, 42).values_at("subscriptionmethod", "pmnotice") == [1, 1]
  [bare, absent, unverified].each do |db|
    raise "Unverified destination accepted" if codec.new(db, engine, tag: tag).write(member: 42, fields: fields, issue: issue)
  end
  add_user(myisam, 42, usergroup: 7, allownotices: 0, email: "rb-#{tag}-42@example.invalid")
  unchanged = row(myisam, 42)
  begin
    codec.new(myisam, engine, tag: tag).write(member: 42, fields: fields, issue: issue)
    raise "Nontransactional destination accepted"
  rescue BoardTransfer::Invalid => error
    raise unless error.message.include?("InnoDB")
  end
  raise "Nontransactional write modified account" unless row(myisam, 42) == unchanged
  puts "mybb18: stock account alert preferences, batched source reads, safe delivery mapping, exact fresh-account guards, rollback, reduced schemas and stock PHP semantics passed."
ensure
  created.reverse_each { |db| db.query("DROP TABLE {prefix}users") }
  connection.close
end
