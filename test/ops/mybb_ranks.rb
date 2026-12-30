#!/usr/bin/env ruby
# Use a private lab socket, an unused PREFIX and an unpacked stock MyBB 1.8
# tree (MYBB_STOCK). Only new synthetic tables are created; no user files.
# DISPOSABLE_TEST=yes PREFIX=mybbrank<unused>_ ruby test/ops/mybb_ranks.rb mybb18
require "json"
require "open3"
require "pathname"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/mybb_ranks"

abort "Choose a disposable MyBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated mybbrank prefix and local socket" unless /\Amybbrank[a-z0-9]{1,14}_\z/.match?(prefix) &&
  socket.start_with?("/") && File.socket?(socket)
stock = Pathname.new(ENV.fetch("MYBB_STOCK")).realpath
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
abort "Use a fresh prefix" unless BoardTransfer::Database.new(connection, prefix).table_names.empty?
source, target, reduced, myisam = %w[src dst mini nontransactional].map do |name|
  BoardTransfer::Database.new(connection, "#{prefix}#{name}_")
end
created = []
codec = BoardMove::MybbRanks
issues = []
issue = lambda do |kind, id, reason|
  raise "Unsafe issue" unless kind == "rank" && id.is_a?(Integer) && id.positive? && !reason.match?(/Secret|@example|Club Captain|Workshop veteran/)
  issues << [id, reason]
end

def stock_ddl(stock, table)
  stock.join("install/resources/mysql_db_tables.php").read[/CREATE TABLE mybb_#{table} \(.*?\n\) ENGINE=MyISAM/m] || raise("Missing stock table")
end

def add_table(db, table, ddl, storage, created)
  db.query(ddl.sub("mybb_#{table}", "{prefix}#{table}").sub("MyISAM", storage))
  created << [db, table]
end

def stock_ladder(db, stock)
  stock.join("install/resources/mysql_db_inserts.php").read.scan(/"(INSERT INTO mybb_usertitles .*?;)";/).flatten.each do |sql|
    db.query(sql.sub(/INSERT INTO mybb_/, "INSERT INTO {prefix}"))
  end
end

def rows(db, table, order)
  result = db.query("SELECT * FROM {prefix}#{table} ORDER BY #{order}")
  result.rows.map { |values| result.fields.zip(values).to_h }
end

def row(db, table, column, id)
  result = db.query("SELECT * FROM {prefix}#{table} WHERE #{column}=#{id}")
  result.fields.zip(result.rows.fetch(0)).to_h
end

def add_user(db, id, **fields)
  db.insert("users", { uid: id, username: "Synthetic#{id}", password: "SyntheticSecret", email: "u#{id}@example.invalid",
    signature: "", buddylist: "", ignorelist: "", pmfolders: "", notepad: "", usernotes: "", usergroup: 2,
    invisible: 1, hideemail: 1, receivepms: 1, postnum: 52 }.merge(fields))
end

def invalid
  yield
  raise "Unsafe write accepted"
rescue BoardTransfer::Invalid
  true
end

def stock_render(stock, target, custom_uid)
  ladder = rows(target, "usertitles", "posts DESC")
  custom = row(target, "users", "uid", custom_uid)
  payload = { "ladder" => ladder, "custom" => custom.slice("uid", "usertitle", "postnum") }
  php = <<~'PHP'
    // PHP 8.5 reports deprecated legacy casts while loading stock files.
    error_reporting(E_ALL & ~E_DEPRECATED);
    require $argv[1].'/inc/functions.php';
    require $argv[1].'/inc/functions_user.php';
    require $argv[1].'/inc/class_datacache.php';
    $payload = json_decode(stream_get_contents(STDIN), true);
    class FixtureDb {
      public $rows;
      function simple_select($table, $columns, $where='', $options=[]) { return new ArrayIterator($this->rows); }
      function fetch_array($cursor) {
        if (!$cursor->valid()) return false;
        $row = $cursor->current(); $cursor->next(); return $row;
      }
    }
    class FixtureCache extends datacache {
      function update($name, $contents) { $this->cache[$name] = $contents; }
      function read($name, $hard=false) { return $this->cache[$name]; }
    }
    $db = new FixtureDb(); $db->rows = $payload['ladder'];
    $cache = new FixtureCache(); $cache->update_usertitles();
    $mybb = (object) ['cache' => $cache, 'user' => $payload['custom']];
    $custom = get_usertitle($mybb->user['uid']);
    $mybb->user = ['uid' => 999, 'usertitle' => '', 'postnum' => 10];
    $at10 = get_usertitle(999);
    $mybb->user['postnum'] = 1;
    $at1 = get_usertitle(999);
    $mybb->user['postnum'] = 50;
    $at50 = get_usertitle(999);
    echo json_encode([$custom, $at10, $at1, $at50]);
  PHP
  out, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "allow_url_fopen=0", "-r", php,
    stock.to_s, stdin_data: JSON.generate(payload))
  raise "Stock MyBB title rendering failed: #{err}" unless status.success? && err.empty? &&
    JSON.parse(out) == ["Club Captain", "Workshop veteran", "Junior Member", "Member"]
  postbit = stock.join("inc/functions_post.php").read
  profile = stock.join("member.php").read
  raise "Stock rank/group semantics changed" unless postbit.include?(%q{if($usergroup['usertitle'] != "" && !$hascustomtitle)}) &&
    postbit.include?(%q{if($post['postnum'] >= $key)}) && profile.include?(%q{if(trim($memprofile['usertitle']) != '')})
end

begin
  [source, target].each do |db|
    %w[usertitles users datacache].each { |table| add_table(db, table, stock_ddl(stock, table), "InnoDB", created) }
    stock_ladder(db, stock)
    db.insert("datacache", title: "usertitles", cache: "Synthetic old cache")
  end
  ["usertitles", "users"].each { |table| add_table(myisam, table, stock_ddl(stock, table), "MyISAM", created) }
  reduced.query("CREATE TABLE {prefix}usertitles (utid INT UNSIGNED PRIMARY KEY, posts INT, title VARCHAR(250)) ENGINE=InnoDB")
  created << [reduced, "usertitles"]
  reduced.query("CREATE TABLE {prefix}users (uid INT PRIMARY KEY, usertitle VARCHAR(250)) ENGINE=InnoDB")
  created << [reduced, "users"]
  absent = BoardTransfer::Database.new(connection, "#{prefix}absent_")
  source.insert("usertitles", utid: 100, posts: 10, title: "Workshop veteran", stars: 7, starimage: "{theme}/star.png")
  source.insert("usertitles", utid: 101, posts: 90, title: "Duplicate A", stars: 2, starimage: "")
  source.insert("usertitles", utid: 102, posts: 90, title: "Duplicate B", stars: 1, starimage: "")
  source.insert("usertitles", utid: 103, posts: 2**31, title: "Invalid threshold", stars: 0, starimage: "")
  source.insert("usertitles", utid: 104, posts: 20, title: "<script>", stars: 1, starimage: "")
  source.insert("usertitles", utid: 105, posts: 600, title: "High stars", stars: 256, starimage: "https://example.invalid/Secret.png")
  source.insert("usertitles", utid: 106, posts: 700, title: "Custom art", stars: 3, starimage: "images/ranks/Club Badge.png")
  add_user(source, 1, usertitle: "Club Captain", usergroup: 4)
  add_user(source, 2, usertitle: "Club Captain")
  add_user(source, 3, usertitle: "", usergroup: 4)
  add_user(source, 4, usertitle: "   ")
  add_user(source, 5, usertitle: "<script>")
  add_user(source, 251, usertitle: "Member")
  add_user(source, 252, usertitle: "Résumé 東京")
  add_user(source, 261, usertitle: "Secret outside selection")
  members = Set.new((1..260).to_a.reverse)
  reader = codec.new(source, "mybb18", issue: issue)
  catalog, assignments = source.snapshot { [reader.catalog(members: members).to_a, reader.assignments(members: members).to_a] }
  automatic = catalog.reject { |fields| fields["minimum"].nil? }
  special = catalog.select { |fields| fields["minimum"].nil? }
  raise "Incorrect rank ladder source coverage" unless automatic.map { |f| f["id"] } == [1, 2, 3, 4, 5, 100, 105, 106] &&
    automatic.find { |f| f["id"] == 100 } == { "id" => 100, "minimum" => 10, "label" => "Workshop veteran", "stars" => 7, "image" => "{theme}/star.png" } &&
    automatic.find { |f| f["id"] == 105 }.values_at("stars", "image") == [0, ""] &&
    automatic.find { |f| f["id"] == 106 }.fetch("image") == "images/ranks/Club Badge.png"
  raise "Explicit custom title IDs or deduplication changed" unless special.map { |f| f["label"] } == ["Club Captain", "Member", "Résumé 東京"] &&
    special.map { |f| f["id"] } == [65_536, 65_537, 65_538] && special.all? { |f| f["stars"] == 0 && f["image"] == "" } &&
    assignments == [[1, 65_536], [2, 65_536], [251, 65_537], [252, 65_538]]
  raise "Source omissions unexplained" unless [101, 102, 103, 104, 105, 5].all? { |id| issues.any? { |reported, _| reported == id } }
  again = codec.new(source, "mybb18", issue: issue)
  ascending_members = Set.new(1..260)
  raise "Nondeterministic special rank identity" unless again.assignments(members: ascending_members).to_a == assignments && again.catalog(members: ascending_members).to_a == catalog

  reduced.insert("usertitles", utid: 70_000, posts: 1, title: "Reduced automatic")
  reduced.insert("users", uid: 42, usertitle: "Reduced special")
  mini = codec.new(reduced, "mybb18", issue: issue)
  raise "Reduced source invented rank data or reused a native ID" unless mini.catalog(members: Set[42]).to_a == [
    { "id" => 70_000, "minimum" => 1, "label" => "Reduced automatic", "stars" => 0, "image" => "" },
    { "id" => 70_001, "minimum" => nil, "label" => "Reduced special", "stars" => 0, "image" => "" }] &&
    mini.assignments(members: Set[42]).to_a == [[42, 70_001]]
  missing = codec.new(absent, "mybb18", issue: issue)
  raise "Absent source fabricated data" unless missing.catalog(members: Set[42]).to_a.empty? && missing.assignments(members: Set[42]).to_a.empty?

  tag = "a" * 12
  accounts = BoardMove::NativeAccounts.new(target, "mybb18", tag + "f" * 52)
  ids = (1..9).to_h do |id|
    [id, accounts.add("id" => id, "name" => "Transfer#{id}", "time" => 123, "status" => "member")]
  end
  target.update("users", "uid", ids[1], additionalgroups: "9", postnum: 52)
  target.update("users", "uid", ids[2], additionalgroups: "9")
  target.update("users", "uid", ids[4], usergroup: 2)
  target.update("users", "uid", ids[5], email: "rb-#{'b' * 12}-5@example.invalid")
  target.update("users", "uid", ids[6], usertitle: "Preexisting title")
  target.update("users", "uid", ids[7], lastactive: 123)
  target.update("users", "uid", ids[8], displaygroup: 4)
  add_user(target, 901, usergroup: 7)
  target.insert("usertitles", utid: 101, posts: 90, title: "Duplicate A", stars: 2, starimage: "")
  target.insert("usertitles", utid: 102, posts: 90, title: "Duplicate A", stars: 2, starimage: "")
  before_ladder, before_users, before_cache = rows(target, "usertitles", "utid"), rows(target, "users", "uid"), rows(target, "datacache", "title")
  writer = codec.new(target, "mybb18", issue: issue, tag: tag)
  workshop = automatic.find { |f| f["id"] == 100 }
  target.snapshot(write: true) do
    title = writer.install(workshop)
    custom = writer.install(special.first)
    raise "Preview failed" unless title && custom && writer.assign(member: ids[1], rank: custom)
    raise "Preview missing custom title" unless row(target, "users", "uid", ids[1])["usertitle"] == "Club Captain"
  end
  raise "Preview left database writes" unless rows(target, "usertitles", "utid") == before_ladder && rows(target, "users", "uid") == before_users
  writer = codec.new(target, "mybb18", issue: issue, tag: tag)
  issues.clear
  native_ids = {}
  target.snapshot(write: true, commit: true) do
    automatic.first(5).each do |fields|
      raise "Exact stock rank not reused" unless writer.install(fields) == fields.fetch("id")
    end
    raise "Conflicting stock threshold overwritten" if writer.install(automatic.first.merge("label" => "Different"))
    raise "Ambiguous threshold reused" if writer.install({ "id" => 90, "minimum" => 90, "label" => "Duplicate A", "stars" => 2, "image" => "" })
    native_ids[100] = writer.install(workshop)
    special.each { |fields| native_ids[fields["id"]] = writer.install(fields) }
    native_ids[105] = writer.install(automatic.find { |f| f["id"] == 105 })
    decorated = writer.install({ "id" => 109, "minimum" => nil, "label" => "Decorated special", "stars" => 4, "image" => "images/rank.png" })
    raise "Native and synthetic identities overlap" unless native_ids.values.all? { |id| id.is_a?(Integer) } &&
      (native_ids.values + [decorated]).uniq.size == native_ids.size + 1 && native_ids[65_536] > 65535
    raise "Special title write failed" unless writer.assign(member: ids[1], rank: native_ids[65_536]) &&
      writer.assign(member: ids[2], rank: native_ids[65_537]) && writer.assign(member: ids[3], rank: decorated)
    [901, *ids.values_at(4, 5, 6, 7, 8), 9999].each do |id|
      raise "Existing or unavailable account assigned" if writer.assign(member: id, rank: native_ids[65_536])
    end
    raise "Reassigned title" if writer.assign(member: ids[1], rank: native_ids[65_537])
    raise "Automatic title assigned explicitly" if writer.assign(member: ids[9], rank: native_ids[100])
    raise "Missing synthetic rank assigned" if writer.assign(member: ids[9], rank: 2**40)
    invalid { writer.assign(member: "9", rank: decorated) }
    tagless = codec.new(target, "mybb18", issue: issue)
    untagged = tagless.install(special.first)
    raise "Unverified tag assignment" if tagless.assign(member: ids[9], rank: untagged)
    raise "Overlong native special title accepted" if writer.install(special.first.merge("label" => "x" * 251))
    raise "Untrusted image path accepted" if writer.install(workshop.merge("minimum" => 17, "image" => "../Secret.png"))
    raise "Invalid ladder text accepted" if writer.install(workshop.merge("minimum" => 18, "label" => "<script>"))
    raise "Invalid threshold accepted" if writer.install(workshop.merge("minimum" => 2**31))
  end
  stored = rows(target, "usertitles", "utid")
  raise "Existing ranks changed or special title inserted into global ladder" unless stored.first(before_ladder.size) == before_ladder && stored.size == before_ladder.size + 2
  raise "Source image path written to new rank" unless row(target, "usertitles", "utid", native_ids[100]).values_at("posts", "title", "stars", "starimage") == [10, "Workshop veteran", 7, ""]
  expected_users = before_users.map do |before|
    changes = { ids[1] => "Club Captain", ids[2] => "Member", ids[3] => "Decorated special" }
    changes.key?(before["uid"]) ? before.merge("usertitle" => changes.fetch(before["uid"])) : before
  end
  raise "Existing user, permission, post count or unrelated field changed" unless rows(target, "users", "uid") == expected_users
  raise "Native cache unexpectedly modified" unless rows(target, "datacache", "title") == before_cache
  raise "Missing cache/image/special decoration warning" unless %w[Rebuild image independent].all? { |text| issues.any? { |_, reason| reason.include?(text) } }
  native_reader = codec.new(target, "mybb18", issue: issue)
  returned = native_reader.catalog(members: ids.values_at(1, 2, 3).to_set).to_a
  raise "Read-back notice used a temporary account ID" unless issues.any? { |id, reason| id == 65_536 && reason.include?("synthetic special") }
  mapped = returned.select { |fields| fields["minimum"].nil? }.to_h { |fields| [fields["label"], fields["id"]] }
  raise "Native custom title roundtrip mismatch" unless native_reader.assignments(members: ids.values_at(1, 2, 3).to_set).to_a == [
    [ids[1], mapped["Club Captain"]], [ids[2], mapped["Member"]], [ids[3], mapped["Decorated special"]] ]
  stock_render(stock, target, ids[1])
  [mini, missing].each do |writer_missing|
    raise "Unavailable rank storage accepted" if writer_missing.install(workshop) || writer_missing.install(special.first)
  end
  nontransactional = codec.new(myisam, "mybb18", issue: issue, tag: tag)
  invalid { nontransactional.install(workshop) }
  invalid { nontransactional.install(special.first) }
  raise "Nontransactional native data changed" unless rows(myisam, "usertitles", "utid").empty? && rows(myisam, "users", "uid").empty?
  puts "mybb18: stock usertitle ladder, deterministic scoped custom titles, exact reuse/conflicts, disabled-account assignments, image evidence, rollback, caches and stock PHP title rendering passed."
ensure
  created.reverse_each { |db, table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
