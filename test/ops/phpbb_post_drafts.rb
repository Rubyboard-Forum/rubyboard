#!/usr/bin/env ruby
require "json"
require "open3"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_post_drafts"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB forum draft prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,32}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

def check(condition, message)
  raise message unless condition
end

def seed(db, member: 10, forum: 4, topic: 0, time: 1550000000, subject: "Draft", body: "Draft body")
  db.insert("drafts", user_id: member, forum_id: forum, topic_id: topic, save_time: time, draft_subject: subject, draft_message: body)
end

def item(id, **attrs)
  { "id" => id, "member" => 10, "forum" => 4, "topic" => 0, "time" => 1550000001,
    "subject" => "Café & \"quote\" 😀", "body" => "[b]Unsent draft[/b]\n<literal> &amp; 😀", "markup" => "bbcode" }.merge(attrs.transform_keys(&:to_s))
end

def rows(db, engine, issue, members: Set[10, 11])
  BoardMove::PhpbbPostDrafts.new(db, engine).read(members: members, forums: Set[4, 5], topics: Set[30, 31], issue: issue).to_a
end

# Compare the stored representations directly with the stock phpBB editor
# unparser. For legacy phpBB the textarea receives HTML-escaped strings.
def stock_text(rows, modern)
  return unless ENV["PHPBB_ROOT"]

  native = <<~PHP
    define('IN_PHPBB', true);
    if ($argv[2] === 'modern') {
      require $argv[1] . '/vendor/s9e/text-formatter/src/Unparser.php';
      $decode = function ($body) { return s9e\\TextFormatter\\Unparser::unparse($body); };
    } else {
      require $argv[1] . '/includes/functions.php';
      require $argv[1] . '/includes/functions_content.php';
      class LocalDraftEvents { public function trigger_event($name, $vars) { return $vars; } }
      $phpbb_dispatcher = new LocalDraftEvents();
      $decode = function ($body) { decode_message($body); return html_entity_decode($body, ENT_QUOTES, 'UTF-8'); };
    }
    $result = [];
    foreach (json_decode(stream_get_contents(STDIN), true) as $row) {
      $result[] = [html_entity_decode($row[0], ENT_QUOTES, 'UTF-8'), $decode($row[1])];
    }
    echo json_encode($result, JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR);
  PHP
  output, errors, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "error_reporting=8191", "-r", native,
    ENV.fetch("PHPBB_ROOT"), modern ? "modern" : "legacy", stdin_data: JSON.generate(rows))
  # PHP versions newer than the archived releases may emit deprecation notices.
  check(status.success?, "Stock phpBB editor unparse failed: #{errors}")
  JSON.parse(output)
end

begin
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Forum draft test prefix already exists")
  db.query(<<~SQL)
    CREATE TABLE {prefix}drafts (
      draft_id MEDIUMINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, user_id MEDIUMINT UNSIGNED NOT NULL,
      topic_id MEDIUMINT UNSIGNED NOT NULL DEFAULT 0, forum_id MEDIUMINT UNSIGNED NOT NULL DEFAULT 0,
      save_time INT UNSIGNED NOT NULL DEFAULT 0, draft_subject VARCHAR(255) NOT NULL, draft_message MEDIUMTEXT NOT NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3
  SQL
  db.query("CREATE TABLE {prefix}users (user_id MEDIUMINT UNSIGNED PRIMARY KEY, user_type TINYINT NOT NULL, user_posts INT NOT NULL DEFAULT 0) ENGINE=InnoDB")
  db.query("CREATE TABLE {prefix}forums (forum_id MEDIUMINT UNSIGNED PRIMARY KEY, forum_type TINYINT NOT NULL, forum_posts INT NOT NULL DEFAULT 0) ENGINE=InnoDB")
  db.query("CREATE TABLE {prefix}topics (topic_id MEDIUMINT UNSIGNED PRIMARY KEY, forum_id MEDIUMINT UNSIGNED NOT NULL, topic_posts INT NOT NULL DEFAULT 0) ENGINE=InnoDB")
  db.query("CREATE TABLE {prefix}posts (post_id MEDIUMINT UNSIGNED PRIMARY KEY) ENGINE=InnoDB")
  db.query("CREATE TABLE {prefix}notifications (notification_id INT UNSIGNED PRIMARY KEY) ENGINE=InnoDB")
  db.query("CREATE TABLE {prefix}search_wordmatch (post_id MEDIUMINT UNSIGNED PRIMARY KEY) ENGINE=InnoDB")
  db = BoardTransfer::Database.new(connection, prefix)
  db.insert("users", user_id: 1, user_type: 2)
  db.insert("users", user_id: 10, user_type: 1, user_posts: 3)
  db.insert("users", user_id: 11, user_type: 0)
  db.insert("users", user_id: 12, user_type: 2)
  db.insert("forums", forum_id: 3, forum_type: 0)
  db.insert("forums", forum_id: 4, forum_type: 1, forum_posts: 8)
  db.insert("forums", forum_id: 5, forum_type: 1)
  db.insert("topics", topic_id: 30, forum_id: 4, topic_posts: 2)
  db.insert("topics", topic_id: 31, forum_id: 5)
  db.insert("posts", post_id: 88)
  db.insert("notifications", notification_id: 9)
  db.insert("search_wordmatch", post_id: 88)

  modern = %w[phpbb32 phpbb33].include?(engine)
  legacy = "[b]café[/b]\n&lt;tag&gt; &amp;amp; &#128512;"
  rich = '<r><B><s>[b]</s>café<e>[/b]</e></B><br/>' + "\n" + '&lt;tag&gt; &amp;amp; &#128512;</r>'
  first = seed(db, subject: "Subject &amp; café &#128512;", body: modern ? rich : legacy)
  duplicate = seed(db, subject: "Another draft in the same forum", time: 1550000002)
  reply = seed(db, topic: 30, subject: "Reply &lt;literal&gt;", body: "[quote=Author]Earlier reply[/quote]")
  other = seed(db, member: 11, forum: 5, topic: 31, subject: "Other owner")
  body_only = seed(db, subject: "", body: "Work in progress")
  subject_only = seed(db, subject: "Work in progress", body: "")
  empty = seed(db, subject: "", body: "")
  mail = seed(db, forum: 0, topic: 0)
  bad = [seed(db, member: 99), seed(db, member: 1), seed(db, forum: 0, topic: 30), seed(db, forum: 3),
    seed(db, topic: 99), seed(db, body: "Encoded &#0; NUL"), seed(db, body: "x" * 500_001),
    seed(db, body: modern ? "<r><B>missing close</r>" : "<tag>native raw markup</tag>")]
  # More than one source page, with duplicate destinations all represented.
  extras = Array.new(25) { seed(db, member: 11, forum: 5) }
  issues = []
  issue = ->(*args) { issues << args }
  before = db.query("SELECT * FROM {prefix}drafts ORDER BY draft_id").rows
  actual = db.snapshot { rows(db, engine, issue).to_h { |row| [row["id"], row] } }
  check(actual.keys.to_set == [first, duplicate, reply, other, body_only, subject_only, empty, *extras].to_set, "Unexpected forum draft identities")
  check(!actual.key?(mail) && !issues.any? { |_, id, _| id == mail }, "PM draft entered forum draft extraction")
  check(actual.fetch(first).slice("subject", "body", "markup") == {
    "subject" => "Subject & café 😀", "body" => "[b]café[/b]\n<tag> &amp; 😀", "markup" => "bbcode" }, "Source editor text lost")
  check(actual.fetch(reply).values_at("forum", "topic", "body") == [4, 30, "[quote=Author]Earlier reply[/quote]"], "Reply target or quoting lost")
  check(actual.fetch(body_only)["subject"] == "" && actual.fetch(subject_only)["body"] == "", "Incomplete writing was lost")
  check(actual.fetch(other)["member"] == 11 && actual.fetch(duplicate)["time"] == 1550000002, "Draft owner or save time lost")
  check(bad.all? { |id| issues.any? { |kind, issue_id, _| kind == "draft" && issue_id == id } }, "Missing omission warning")
  check(rows(db, engine, issue, members: Set[10]).all? { |row| row["member"] == 10 }, "Draft for an excluded owner escaped")
  check(before == db.query("SELECT * FROM {prefix}drafts ORDER BY draft_id").rows, "Native source drafts changed")

  source_stored = before.find { |row| row[0] == first }.last(2)
  if (decoded = stock_text([source_stored], modern))
    check(decoded == [actual.fetch(first).values_at("subject", "body")], "Source differs from stock editor text")
  end

  unchanged_tables = %w[users forums topics posts notifications search_wordmatch]
  unchanged = unchanged_tables.to_h { |name| [name, db.query("SELECT * FROM {prefix}#{name} ORDER BY 1").rows] }
  db.snapshot(write: true, commit: false) do
    adapter = BoardMove::PhpbbPostDrafts.new(db, engine)
    expected = [item(100), item(101, topic: 30), item(102), item(103, member: 11, forum: 5, topic: 31),
      item(104, subject: "", markup: "plain", question: "Draft poll", options: "A\nB", days: "2")]
    ids = expected.map { |row| adapter.write(row, issue: issue) }
    check(ids.all? { |id| id.is_a?(Integer) } && ids.uniq.size == expected.size, "Drafts were overwritten or not inserted")
    returned = rows(db, engine, issue).to_h { |row| [row["id"], row] }
    expected.zip(ids).each do |row, id|
      check(returned.fetch(id) == row.slice("member", "forum", "topic", "time", "subject", "body").merge("id" => id, "markup" => "bbcode"), "Native draft did not round-trip exact editable text or destination")
    end
    check(issues.any? { |kind, id, reason| kind == "draft" && id == 104 && reason.include?("poll") }, "Native draft poll omission unreported")
    check(issues.any? { |kind, id, reason| kind == "draft" && id == 104 && reason.include?("editor") }, "Native markup change unreported")
    written = ids.map do |id|
      db.query("SELECT draft_subject,draft_message FROM {prefix}drafts WHERE draft_id=#{id}").rows.first
    end
    check(written.all? { |_, body| !body.include?("<literal>") && body.start_with?("<t>") == modern }, "Wrong destination native draft encoding")
    if (decoded = stock_text(written, modern))
      check(decoded == expected.map { |row| row.values_at("subject", "body") }, "Native editor differs from original writing")
    end
    count = db.query("SELECT COUNT(*) FROM {prefix}drafts").rows.dig(0, 0)
    invalid = [item(200, member: 99), item(201, member: 1), item(202, member: 12), item(203, forum: 3), item(204, forum: 0),
      item(205, forum: 99), item(206, topic: 99), item(207, forum: 5, topic: 30), item(208, subject: "x" * 256),
      item(209, subject: "<" * 100), item(210, body: "x" * 500_001), item(211, body: "\0"), item(212, body: "\xff".b)]
    invalid << item(213, body: "XML\u0001control") if modern
    invalid.each { |row| check(adapter.write(row, issue: issue).nil?, "Unsafe or unrepresentable draft accepted") }
    check(db.query("SELECT COUNT(*) FROM {prefix}drafts").rows.dig(0, 0) == count, "Omitted draft created destination rows")
    check(unchanged == unchanged_tables.to_h { |name| [name, db.query("SELECT * FROM {prefix}#{name} ORDER BY 1").rows] }, "Draft write modified posts, counters, users, search or notifications")
  end
  check(before == db.query("SELECT * FROM {prefix}drafts ORDER BY draft_id").rows, "Rolled-back draft left native rows")

  db.query("ALTER TABLE {prefix}drafts ENGINE=MyISAM")
  db = BoardTransfer::Database.new(connection, prefix)
  db.snapshot(write: true, commit: false) do
    check(BoardMove::PhpbbPostDrafts.new(db, engine).write(item(300), issue: issue).nil?, "Nontransactional native draft write accepted")
  end
  check(before == db.query("SELECT * FROM {prefix}drafts ORDER BY draft_id").rows, "Nontransactional draft write escaped rollback")

  sparse = BoardTransfer::Database.new(connection, "#{prefix}sparse_")
  check(sparse.table_names.empty?, "Sparse prefix already exists")
  check(rows(sparse, engine, issue).empty?, "Missing native draft table failed")
  sparse.query("CREATE TABLE {prefix}drafts (draft_id INT PRIMARY KEY,user_id INT)")
  sparse = BoardTransfer::Database.new(connection, "#{prefix}sparse_")
  check(rows(sparse, engine, issue).empty?, "Incomplete draft schema emitted rows")
  check(BoardMove::PhpbbPostDrafts.new(sparse, engine).write(item(301), issue: issue).nil?, "Incomplete draft schema accepted a write")
  puts "#{engine}: new topic and reply drafts, separate owner and repeated destination, exact editable BBCode/Unicode, neutral transactional write and omissions passed#{' with stock phpBB editor decoding' if ENV['PHPBB_ROOT']}"
ensure
  connection.close
end
