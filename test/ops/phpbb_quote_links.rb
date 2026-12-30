#!/usr/bin/env ruby
require "cgi"
require "json"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_quote_links"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB quote prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,32}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

def check(condition, message)
  raise message unless condition
end

def stock(body)
  result, errors, status = Open3.capture3(ENV.fetch("PHP_BIN", "php"), "-d", "error_reporting=8191",
    File.join(__dir__, "phpbb_quote_links_renderer.php"), ENV.fetch("PHPBB_ROOT"), stdin_data: JSON.generate(body))
  check(status.success?, "Stock phpBB quote formatter failed: #{errors}\n#{result}")
  JSON.parse(result)
end

def normalized(raw, uid = "")
  text = raw.gsub(/<br\s*\/?>\n?/i, "\n").gsub(/<[^<>]*>/, "")
  text = text.gsub(":#{uid}]", "]") unless uid.empty?
  CGI.unescapeHTML(text)
end

def seed(db, raw, uid: "")
  db.insert("posts", post_text: raw, bbcode_uid: uid)
end

begin
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Quote fixture prefix already exists")
  db.query(<<~SQL)
    CREATE TABLE {prefix}posts (
      post_id MEDIUMINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, post_text MEDIUMTEXT NOT NULL,
      bbcode_uid VARCHAR(8) NOT NULL DEFAULT ''
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3
  SQL
  db.query("CREATE TABLE {prefix}privmsgs (msg_id MEDIUMINT UNSIGNED PRIMARY KEY, message_text MEDIUMTEXT NOT NULL) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3")
  db = BoardTransfer::Database.new(connection, prefix)
  adapter = BoardMove::PhpbbQuoteLinks.new(db, engine)
  issues = []
  issue = ->(*args) { issues << args }

  if %w[phpbb30 phpbb31].include?(engine)
    body = '[quote="Alice":1234abcd]Earlier post[/quote:1234abcd]'
    post = seed(db, body, uid: "1234abcd")
    check(adapter.read(post_id: post, text: normalized(body, "1234abcd"), issue: issue).empty?, "Old phpBB username-only quote received an invented target")
    # Even manually typed numeric metadata has no real quote link on the old renderer.
    body = '[quote="Alice" post_id=42]Earlier post[/quote]'
    old_literal = seed(db, body)
    check(adapter.read(post_id: old_literal, text: body, issue: issue).empty? && issues.empty?, "Legacy quote acquired a target")
    puts "#{engine}: old username-only and literal numeric quote headers safely retained without link"
  else
    bare = "[quote=Alice post_id=42 time=1550000000 user_id=7]"
    double = '[quote="Béa Smith" time=1550000001 post_id=43 user_id=8]'
    single = %q([quote='Clare "quoted"' post_id=44])
    escaped = %q([quote='D\\'Arco' post_id=45])
    named = "[quote author=Eve post_id=46]"
    content = "#{bare}Outer café #{double}Inside[/quote] still outer[/quote]\n#{single}Other[/quote]\n#{escaped}Apostrophe[/quote]\n#{named}Named[/quote]"
    source = stock(content)
    # An identical literal header immediately precedes the true node. It
    # must not steal the real reference's normalized byte position.
    prefix_text = "Café & cinema\n#{bare}Literal text[/quote]\n"
    source = source.sub(/\A<r>/, "<r>#{CGI.escapeHTML(prefix_text)}")
    post = seed(db, source)
    text = normalized(source)
    links = adapter.read(post_id: post, text: text, issue: issue)
    expected = [[text.b.rindex(bare.b), 42], [text.b.index(double.b), 43], [text.b.index(single.b), 44],
      [text.b.index(escaped.b), 45], [text.b.index(named.b), 46]]
    check(links == expected && issues.empty?, "Stock quote variants or exact UTF-8 header positions changed: #{links.inspect} / #{expected.inspect} / #{issues.inspect}")

    issues.clear
    check(adapter.read(post_id: post, text: text + "changed", issue: issue).empty? && issues.any?, "Changed normalized source accepted")
    pm = stock("[quote=Alice msg_id=42 time=1550000000 user_id=7]Private quote[/quote]")
    pm_post = seed(db, pm)
    check(adapter.read(post_id: pm_post, text: normalized(pm), issue: issue).empty?, "PM quote treated as a post reference")
    db.insert("privmsgs", msg_id: 999, message_text: source)
    check(adapter.read(post_id: 999, text: text, issue: issue).empty?, "Quote parser consulted private mail records")

    literal = "<t>#{CGI.escapeHTML(bare + 'Literal[/quote]')}</t>"
    literal_post = seed(db, literal)
    check(adapter.read(post_id: literal_post, text: normalized(literal), issue: issue).empty?, "Literal text acquired a reference")
    code = stock("[code]#{bare}Code example[/quote][/code]")
    code_post = seed(db, code)
    check(adapter.read(post_id: code_post, text: normalized(code), issue: issue).empty?, "Code example acquired a reference")
    corrupt_code = "<r><CODE><s>[code]</s>#{stock(bare + 'Code quote[/quote]').delete_prefix('<r>').delete_suffix('</r>')}<e>[/code]</e></CODE></r>"
    corrupt_code_post = seed(db, corrupt_code)
    check(adapter.read(post_id: corrupt_code_post, text: normalized(corrupt_code), issue: issue).empty?, "Unexpected real-looking node inside code acquired a reference")

    malformed = stock(bare + "Unlinked[/quote]")
    mismatch = malformed.sub('post_id="42"', 'post_id="43"')
    [mismatch, malformed.sub('author="Alice"', 'author="Bob"'), malformed.sub('<e>[/quote]</e>', ''),
      malformed.sub('</QUOTE>', '</WRONG>')].each do |raw|
      broken = seed(db, raw)
      issues.clear
      check(adapter.read(post_id: broken, text: normalized(raw), issue: issue).empty? && issues.any?, "Unverified native quote metadata escaped")
    end
    mixed = stock("[quote=Alice post_id=42 msg_id=77]Mixed target[/quote]")
    mixed_post = seed(db, mixed)
    check(adapter.read(post_id: mixed_post, text: normalized(mixed), issue: issue).empty?, "Mixed PM and post reference accepted")

    linked_to_self = seed(db, "")
    raw = stock("[quote=Alice post_id=#{linked_to_self}]Self[/quote]")
    db.update("posts", "post_id", linked_to_self, post_text: raw)
    check(adapter.read(post_id: linked_to_self, text: normalized(raw), issue: issue).empty?, "Self quote allowed")

    check(issues.all? { |kind, id, reason| kind == "quote_ref" && id.is_a?(Integer) && !reason.match?(/Alice|Private quote|42|Café/) }, "Private content appeared in a source issue")
    puts "#{engine}: stock quote variants, nested and UTF-8 exact positions, literal/code/PM exclusions, wrong metadata, unavailable and self references passed"
  end

  sparse = BoardTransfer::Database.new(connection, "#{prefix}sparse_")
  check(sparse.table_names.empty?, "Sparse quote prefix already exists")
  sparse.query("CREATE TABLE {prefix}posts (post_id INT PRIMARY KEY)")
  sparse = BoardTransfer::Database.new(connection, "#{prefix}sparse_")
  check(BoardMove::PhpbbQuoteLinks.new(sparse, engine).read(post_id: 1, text: "[quote=Name post_id=42]text[/quote]", issue: issue).empty?, "Sparse quote storage raised unexpectedly")
ensure
  connection.close
end
