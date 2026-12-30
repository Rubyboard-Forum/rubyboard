#!/usr/bin/env ruby
# Use a private lab socket, an unused PREFIX and an unpacked stock MyBB 1.8
# tree (MYBB_STOCK). Temporary files and tables contain synthetic artwork only.
# DISPOSABLE_TEST=yes PREFIX=mybbart<unused>_ ruby test/ops/mybb_artwork.rb mybb18
require "json"
require "open3"
require "pathname"
require "set"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/mybb_artwork"

abort "Choose a disposable MyBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV == ["mybb18"]
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
abort "Use a dedicated mybbart prefix and local socket" unless /\Amybbart[a-z0-9]{1,14}_\z/.match?(prefix) &&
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
codec = BoardMove::MybbArtwork
issues = []
issue = lambda do |kind, id, reason|
  raise "Unsafe issue" unless kind == "artwork" && id.is_a?(Integer) && id.positive? && !reason.match?(/Secret|rb[a-f0-9]{16}|Club &/)
  issues << [id, reason]
end

def stock_ddl(stock, table)
  stock.join("install/resources/mysql_db_tables.php").read[/CREATE TABLE mybb_#{table} \(.*?\n\) ENGINE=MyISAM/m] || raise("Missing stock table")
end

def add_table(db, table, ddl, storage, created)
  db.query(ddl.sub("mybb_#{table}", "{prefix}#{table}").sub("MyISAM", storage))
  created << [db, table]
end

def stock_definitions(db, stock)
  stock.join("install/resources/mysql_db_inserts.php").read.scan(/"(INSERT INTO mybb_(?:smilies|icons) .*?;)";/).flatten.each do |sql|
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

def invalid
  yield
  raise "Unsafe write accepted"
rescue BoardTransfer::Invalid
  true
end

def stock_render(stock, target, smiley, icon, thread_icon)
  names = %w[smilie posticons posticons_icon postbit_icon forumdisplay_thread_icon]
  xml = stock.join("install/resources/mybb_theme.xml").read
  templates = names.to_h do |name|
    [name, xml[/<template name="#{name}"[^>]*><!\[CDATA\[(.*?)\]\]><\/template>/m, 1] || raise("Missing stock template")]
  end
  payload = { "templates" => templates, "smilies" => rows(target, "smilies", "disporder"), "icons" => rows(target, "icons", "iid"),
    "icon" => icon, "thread_icon" => thread_icon }
  php = <<~'PHP'
    // PHP 8.5 deprecates legacy casts in stock MyBB before execution.
    error_reporting(E_ALL & ~E_DEPRECATED);
    require $argv[1].'/inc/functions.php';
    require $argv[1].'/inc/class_core.php';
    require $argv[1].'/inc/class_parser.php';
    require $argv[1].'/inc/class_templates.php';
    require $argv[1].'/inc/class_datacache.php';
    $payload = json_decode(stream_get_contents(STDIN), true);
    // Run native cache builders in memory with the actual SQL definition rows.
    // The test never alters the application's persistent cache or settings.
    class FixtureDb {
      public $rows;
      function simple_select($table, $columns, $where='', $options=[]) { return new ArrayIterator($this->rows[$table]); }
      function fetch_array($cursor) {
        if (!$cursor->valid()) return false;
        $row = $cursor->current(); $cursor->next(); return $row;
      }
    }
    class FixtureCache extends datacache {
      function update($name, $contents) { $this->cache[$name] = $contents; }
      function read($name, $hard=false) { return $this->cache[$name]; }
    }
    $db = new FixtureDb(); $db->rows = ['smilies' => $payload['smilies'], 'icons' => $payload['icons']];
    $cache = new FixtureCache(); $cache->update_smilies(); $cache->update_posticons();
    $mybb = (new ReflectionClass('MyBB'))->newInstanceWithoutConstructor();
    $mybb->settings = ['bburl' => '', 'usecdn' => 0, 'tplhtmlcomments' => 0];
    $mybb->input = []; $mybb->dev_mode = 0;
    $theme = ['imgdir' => 'images'];
    $lang = (object) ['post_icon' => 'Post icon', 'no_post_icon' => 'No icon'];
    $templates = new templates(); $templates->cache = $payload['templates'];
    $parser = new postParser();
    $parsed = $parser->parse_smilies($parser->parse_html('Synthetic :club_wave: and :club_alt:'));
    $icon = $payload['icon'];
    $picker = get_post_icons();
    // The stock postbit and topic list render the separately selected ids.
    $icon = $cache->read('posticons')[$payload['icon']];
    $icon['path'] = htmlspecialchars_uni($icon['path']); $icon['name'] = htmlspecialchars_uni($icon['name']);
    eval('$post = "'.$templates->get('postbit_icon').'";');
    $icon = $cache->read('posticons')[$payload['thread_icon']];
    $icon['path'] = htmlspecialchars_uni($icon['path']); $icon['name'] = htmlspecialchars_uni($icon['name']);
    eval('$thread = "'.$templates->get('forumdisplay_thread_icon').'";');
    echo json_encode([$parsed, $picker, $post, $thread]);
  PHP
  out, err, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "allow_url_fopen=0", "-r", php,
    stock.to_s, stdin_data: JSON.generate(payload))
  raise "Stock MyBB rendering failed: #{err}" unless status.success? && err.empty?
  parsed, picker, post, thread = JSON.parse(out)
  smile_path = row(target, "smilies", "sid", smiley).fetch("image")
  icon_path = row(target, "icons", "iid", icon).fetch("path")
  thread_path = row(target, "icons", "iid", thread_icon).fetch("path")
  raise "Native parser did not render both aliases" unless parsed.scan(smile_path).size == 2 && !parsed.include?(":club_")
  raise "Native picker omitted or selected the wrong icon" unless picker.include?(%Q[value="#{icon}" checked="checked"]) &&
    picker.scan('checked="checked"').size == 1 && picker.include?(icon_path)
  raise "Native icon renderer rendered wrong image" unless post.include?(icon_path) && thread.include?(thread_path) &&
    !post.include?(thread_path) && !thread.include?(icon_path)
  source = stock.join("inc/datahandlers/post.php").read
  raise "MyBB first post update semantics changed" unless source.include?(%q{$this->thread_update_data['icon'] = (int)$post['icon']}) &&
    source.include?(%q{$this->post_update_data['icon'] = (int)$post['icon']})
end

begin
  [source, target].each do |db|
    %w[smilies icons posts threads datacache].each { |table| add_table(db, table, stock_ddl(stock, table), "InnoDB", created) }
    stock_definitions(db, stock)
    db.insert("datacache", title: "smilies", cache: "Synthetic old cache")
    db.insert("datacache", title: "posticons", cache: "Synthetic old cache")
  end
  add_table(myisam, "smilies", stock_ddl(stock, "smilies"), "MyISAM", created)
  reduced.query("CREATE TABLE {prefix}icons (iid INT PRIMARY KEY, name VARCHAR(120)) ENGINE=InnoDB")
  created << [reduced, "icons"]
  absent = BoardTransfer::Database.new(connection, "#{prefix}absent_")
  baseline = codec.new(source, "mybb18", issue: issue).catalog(forums: Set[1]).to_a
  raise "Stock definitions not readable" unless baseline.size == rows(source, "icons", "iid").size + rows(source, "smilies", "sid").size &&
    baseline.all? { |fields, path| stock.join(path).file? && fields["forum"] == 0 && fields["row"] == 0 }
  # Include aliases exactly as MyBB stores (newline separated, case-sensitive).
  source.insert("smilies", sid: 101, name: "Club & réunion", find: ":club_wave:\n:club_alt:", image: "images/smilies/extra/Club.png",
    disporder: 42, showclickable: 0)
  source.insert("icons", iid: 101, name: "Club icon", path: "images/icons/extra/Club.png")
  bad_paths = ["https://example.invalid/Secret.png", "images/smilies/../Secret.png", "images/smilies/", "images/icons/Secret.png",
    "{theme}/smilies/Secret.png", "images/smilies/%2e%2e/Secret.png", "images/smilies//Secret.png"]
  bad_paths.each_with_index do |bad, index|
    source.insert("smilies", sid: 110 + index, name: "Synthetic", find: ":bad#{index}:", image: bad, disporder: 50 + index, showclickable: 1)
  end
  [":a:\n", ":a:\n:a:", ":a:\r\n:b:", "x" * 97].each_with_index do |bad, index|
    source.insert("smilies", sid: 130 + index, name: "Synthetic", find: bad, image: "images/smilies/test.png", disporder: 80 + index, showclickable: 1)
  end
  source.insert("smilies", sid: 140, name: "Synthetic", find: ":invisible:", image: "images/smilies/test.png", disporder: 90, showclickable: 2)
  reader = codec.new(source, "mybb18", issue: issue)
  catalog = source.snapshot { reader.catalog(forums: Set[1]).to_a }
  expected_smiley = { "kind" => "smiley", "id" => 101, "label" => "Club & réunion", "codes" => [":club_wave:", ":club_alt:"],
    "position" => 42, "visible" => false, "forum" => 0, "row" => 0 }
  expected_icon = { "kind" => "icon", "id" => 101, "label" => "Club icon", "codes" => [], "position" => 0,
    "visible" => true, "forum" => 0, "row" => 0 }
  raise "Invalid artwork leaked or valid source omitted" unless catalog.size == baseline.size + 2 &&
    catalog.include?([expected_smiley, "images/smilies/extra/Club.png"]) && catalog.include?([expected_icon, "images/icons/extra/Club.png"]) &&
    issues.size == bad_paths.size + 5
  [source, target].each do |db|
    [1, 2, 252, 253].each do |id|
      db.insert("threads", tid: id, fid: 1, notes: "", firstpost: id, visible: 1)
      db.insert("posts", pid: id, tid: id, fid: 1, message: "Plain :club_wave:", visible: 1, smilieoff: 1)
    end
  end
  source.update("threads", "tid", 1, icon: 101)
  source.update("threads", "tid", 253, icon: 101)
  source.update("posts", "pid", 1, icon: 1)
  source.update("posts", "pid", 252, icon: 101)
  source.update("posts", "pid", 253, icon: 101)
  linked = reader.links(posts: Set.new(1..252), topics: Set[1, 2]).to_a
  raise "Out-of-scope or incorrect icon links" unless linked == [["post", 1, 1], ["post", 252, 101], ["topic", 1, 101]]
  raise "Absent/limited catalog fabricated definitions" unless [absent, reduced].all? do |db|
    codec.new(db, "mybb18", issue: issue).catalog(forums: Set[1]).to_a.empty?
  end

  existing = { "smilies" => rows(target, "smilies", "sid"), "icons" => rows(target, "icons", "iid"),
    "posts" => rows(target, "posts", "pid"), "threads" => rows(target, "threads", "tid"), "datacache" => rows(target, "datacache", "title") }
  writer = codec.new(target, "mybb18", issue: issue)
  issue_count = issues.size
  Dir.mktmpdir("mybb-artwork", ENV["QA_DIR"]) do |tmp|
    written = []
    root = Pathname.new(tmp)
    png = stock.join("images/smilies/smile.png").binread
    write_file = lambda do |relative|
      raise "Unexpected native file path" unless relative.match?(%r{\Aimages/(smilies|icons)/rb[0-9a-f]{16}\.png\z})
      file = root.join(relative)
      file.dirname.mkpath
      File.open(file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |io| io.binmode; io.write(png) }
      written << relative
    end
    args = { forums: { 1 => 2 }, filename: "rb#{'a' * 16}.png", width: 16, height: 16 }
    # Reject malformed input before yielding any image path or doing DML.
    [{ "codes" => [":a:\n:b:"] }, { "label" => "<script>" }, { "id" => 0 }, { "visible" => 1 }].each do |bad|
      invalid { writer.install(expected_smiley.merge(bad), **args) { raise "Invalid file write" } }
    end
    invalid { writer.install(expected_smiley, **args.merge(filename: "../Secret.png")) { raise "Invalid file write" } }
    invalid { writer.install(expected_smiley, **args.merge(width: 193)) { raise "Invalid file write" } }
    target.snapshot(write: true, commit: true) do
      [expected_smiley.merge("codes" => [":club_wave:", ":)"]), expected_smiley.merge("codes" => ["ordinary"]),
        expected_smiley.merge("forum" => 1), expected_icon.merge("visible" => false), expected_icon.merge("forum" => 1),
        expected_icon.merge("label" => "Bug"), expected_icon.merge("label" => "x" * 121)].each do |collision|
        raise "Unrepresentable artwork installed" if writer.install(collision, **args) { raise "Unexpected file write" }
      end
    end
    raise "Refused art changed definitions" unless rows(target, "smilies", "sid") == existing["smilies"] && rows(target, "icons", "iid") == existing["icons"]
    target.snapshot(write: true) do
      preview = writer.install(expected_smiley.merge("visible" => true), **args, &write_file)
      raise "Preview failed" unless preview.is_a?(Integer)
    end
    raise "SQL preview altered native definitions" unless rows(target, "smilies", "sid") == existing["smilies"]
    root.join(written.pop).delete
    writer = codec.new(target, "mybb18", issue: issue)
    smiley, icon = nil, nil
    target.snapshot(write: true, commit: true) do
      # Source order collides with stock definition; add at the end, preserving the existing rows.
      smiley = writer.install(expected_smiley.merge("visible" => true, "position" => 1, "row" => 2), **args, &write_file)
      raise "New smiley missing" unless smiley.is_a?(Integer)
      hidden = writer.install(expected_smiley.merge("id" => 102, "codes" => [":Cool:"], "position" => 99),
        **args.merge(filename: "rb#{'b' * 16}.png"), &write_file)
      raise "Case-sensitive alias not preserved" unless hidden.is_a?(Integer) && row(target, "smilies", "sid", hidden).fetch("showclickable") == 0
      icon = writer.install(expected_icon.merge("position" => 5), **args.merge(filename: "rb#{'c' * 16}.png"), &write_file)
      raise "New icon missing" unless icon.is_a?(Integer)
      collision = writer.install(expected_icon.merge("label" => "New name"), **args.merge(filename: "rb#{'c' * 16}.png")) { raise "Reused file path" }
      raise "Existing image path reused" if collision
      writer.link(kind: "post", target: 1, icon: icon)
      writer.link(kind: "topic", target: 1, icon: 1) # Exact stock match, reused by caller.
      raise "Unrequested partner icon changed" unless row(target, "posts", "pid", 1)["icon"] == icon && row(target, "threads", "tid", 1)["icon"] == 1
      invalid { writer.link(kind: "post", target: 1, icon: 1) }
      invalid { writer.link(kind: "topic", target: 253, icon: 65_535) }
      invalid { writer.link(kind: "post", target: 9999, icon: icon) }
      invalid { writer.link(kind: "post", target: "1", icon: icon) }
    end
    raise "Existing stock definitions overwritten" unless rows(target, "smilies", "sid").first(existing["smilies"].size) == existing["smilies"] &&
      rows(target, "icons", "iid").first(existing["icons"].size) == existing["icons"]
    restored = writer.catalog(forums: Set[2]).to_a
    found = restored.find { |fields, _| fields["kind"] == "smiley" && fields["id"] == smiley }
    raise "Native artwork metadata roundtrip mismatch" unless found && found[0]["codes"] == expected_smiley["codes"] &&
      found[0]["label"] == expected_smiley["label"] && found[0]["visible"] && found[0]["position"] > existing["smilies"].map { |r| r["disporder"] }.max &&
      found[0]["row"] == 0 && found[1] == written.first
    raise "Native artwork bytes or file paths changed" unless written.size == 3 && written.all? { |path| root.join(path).binread == png }
    raise "Wrong returned icon links" unless writer.links(posts: Set[1, 2, 253], topics: Set[1, 2, 253]).to_a == [["post", 1, icon], ["topic", 1, 1]]
    raise "Other post data changed" unless rows(target, "posts", "pid").map { |r| r.except("icon") } == existing["posts"].map { |r| r.except("icon") } &&
      rows(target, "threads", "tid").map { |r| r.except("icon") } == existing["threads"].map { |r| r.except("icon") }
    raise "Native cache unexpectedly changed" unless rows(target, "datacache", "title") == existing["datacache"]
    raise "Missing cache rebuild warning" unless issues.drop(issue_count).any? { |_, reason| reason.include?("Rebuild MyBB") }
    stock_render(stock, target, smiley, icon, 1)
    [reduced, absent].each do |db|
      adapter = codec.new(db, "mybb18", issue: issue)
      raise "Unavailable storage accepted" if adapter.install(expected_icon, **args) { raise "Unexpected artwork file" }
      raise "Unavailable link storage accepted" if adapter.link(kind: "post", target: 1, icon: 1)
    end
    invalid { codec.new(myisam, "mybb18", issue: issue).install(expected_smiley, **args) { raise "Nontransactional file write" } }
  end
  puts "mybb18: stock artwork catalog and aliases, scoped links, transactional install/reuse/collision checks, path and markup safeguards, stock cache/parser/edit picker and independent topic/post icon render passed."
ensure
  created.reverse_each { |db, table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
