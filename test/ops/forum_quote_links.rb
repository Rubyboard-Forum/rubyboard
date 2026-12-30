#!/usr/bin/env ruby
# Run only on a fresh synthetic forum installer schema. All seeded posts,
# members, boards and settings are rolled back.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/forum_quote_links"

engine = ARGV.fetch(0)
abort "Use a fresh disposable native forum installer schema" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21 mybb18].include?(engine)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))

def check(value, message)
  raise message unless value
end

begin
  smf = engine.start_with?("smf")
  member_table, member_key, name_key, post_table, post_key, body_key, visible_key = smf ?
    %w[members id_member real_name messages id_msg body approved] : %w[users uid username posts pid message visible]
  check(db.query("SELECT COUNT(*) FROM {prefix}#{member_table}").rows == [[0]], "Use empty synthetic members")
  db.require_transactional!(smf ? %w[members messages topics boards settings] : %w[users posts threads forums])
  original = db.query("SELECT #{post_key},#{body_key} FROM {prefix}#{post_table} ORDER BY #{post_key}").rows
  db.snapshot(write: true, commit: false) do
    now = Time.now.to_i - 3600
    accounts = BoardMove::NativeAccounts.new(db, engine, "quote-reference-fixture")
    %w[Alice Clare Robin].each_with_index { |name, index| accounts.add({ "id" => index + 1, "name" => name, "time" => now }) }
    alice, clare, robin = accounts.ids.values_at(1, 2, 3)
    names = ["Café & O'Neil", 'Anne "Reader" Lee', "Previous name"]
    native_name = ->(name) { smf ? CGI.escapeHTML(name) : name }
    [alice, clare, robin].zip([names[0], names[1], "Renamed member"]).each do |member, name|
      db.update(member_table, member_key, member, name_key.to_sym => native_name.call(name))
    end

    if smf
      category = db.query("SELECT id_cat FROM {prefix}categories ORDER BY id_cat LIMIT 1").rows.dig(0, 0) || db.insert("categories", name: "Fixture category")
      forum_a = db.insert("boards", id_cat: category, name: "Fixture A", description: "")
      forum_b = db.insert("boards", id_cat: category, name: "Fixture B", description: "")
      topic_a = db.insert("topics", id_board: forum_a, approved: 1)
      topic_b = db.insert("topics", id_board: forum_b, approved: 1)
      hidden_topic = db.insert("topics", id_board: forum_a, approved: 0, id_first_msg: 8_000_000, id_last_msg: 8_000_000)
      seed = ->(forum, topic, member, name, stamp, visible) do
        db.insert("messages", id_board: forum, id_topic: topic, id_member: member, poster_name: native_name.call(name),
          poster_time: stamp, subject: "Synthetic quote fixture", body: "Quoted original", approved: visible)
      end
    else
      forum_a, forum_b = %w[Fixture-A Fixture-B].map do |name|
        db.insert("forums", name: name, description: "", type: "f", parentlist: "", rules: "", allowmycode: 1)
      end
      topic_a = db.insert("threads", fid: forum_a, subject: "Fixture A", notes: "", visible: 1)
      topic_b = db.insert("threads", fid: forum_b, subject: "Fixture B", notes: "", visible: 1)
      hidden_topic = db.insert("threads", fid: forum_a, subject: "Hidden fixture", notes: "", visible: 0)
      seed = ->(forum, topic, member, name, stamp, visible) do
        db.insert("posts", fid: forum, tid: topic, uid: member, username: native_name.call(name),
          dateline: stamp, subject: "Synthetic quote fixture", message: "Quoted original", visible: visible)
      end
    end
    first = seed.call(forum_a, topic_a, alice, names[0], now, 1)
    second = seed.call(forum_b, topic_b, clare, names[1], now + 1, 1)
    renamed = seed.call(forum_a, topic_a, robin, names[2], now + 2, 1)
    hidden = seed.call(forum_a, topic_a, alice, names[0], now + 3, 0)
    hidden_thread = seed.call(forum_a, hidden_topic, alice, names[0], now + 4, 1)
    ambiguous_name = smf ? "Alias link=topic=#{topic_b}.msg#{second}#msg#{second}" : "rapid=#{second}"
    ambiguous = seed.call(forum_a, topic_a, 0, ambiguous_name, now + 5, 1)
    post = seed.call(forum_a, topic_a, alice, names[0], now + 30, 1)
    if smf
      db.update("topics", "id_topic", topic_a, id_first_msg: first, id_last_msg: post)
      db.update("topics", "id_topic", topic_b, id_first_msg: second, id_last_msg: second)
      db.update("topics", "id_topic", hidden_topic, id_first_msg: hidden_thread, id_last_msg: hidden_thread)
    end

    header = lambda do |id, name, stamp, topic = topic_a, legacy = false|
      if smf
        link = engine == "smf20" || legacy ? "topic=#{topic}.msg#{id}#msg#{id}" : "msg=#{id}"
        "[quote author=#{native_name.call(name)} link=#{link} date=#{stamp}]"
      else
        delimiter = name.include?('"') ? "'" : '"'
        "[quote=#{delimiter}#{name}#{delimiter} pid='#{id}' dateline='#{stamp}']"
      end
    end
    first_header = header.call(first, names[0], now)
    second_header = header.call(second, names[1], now + 1, topic_b)
    old_header = header.call(renamed, names[2], now + 2)
    separator = smf ? "\r<br>" : "\r\n"
    source = BoardTransfer::Source.new(db, engine)
    discussion_target = BoardTransfer::Target.new(db, engine, {})
    decode = ->(value) { source.send(:plain_text, value, "") }
    block = ->(opener, body = "Quoted excerpt") { [opener, body, "[/quote]"].join(separator) }
    raw = +""
    expected = []
    add = ->(chunk, placements = []) do
      raw << separator unless raw.empty?
      start = decode.call(raw).bytesize
      placements.each { |offset, id| expected << [start + offset, id] }
      raw << chunk
    end

    # Escaped native brackets decode to a byte-identical earlier source
    # quote header. Never choose that first normalized substring by name.
    if smf
      add.call(discussion_target.send(:smf_body, decode.call(block.call(first_header))))
    else
      add.call("\\#{block.call(first_header)}")
    end
    %w[code php nobbc url].each do |tag|
      add.call(["[#{tag}]", block.call(first_header), "[/#{tag}]"].join(separator))
    end
    add.call(["```", block.call(first_header), "```"].join(separator))
    add.call(["<code>", block.call(first_header), "</code>"].join(separator))
    add.call(["<!--", block.call(first_header), "-->"].join(separator))
    add.call("Prefix Café & punctuation")
    add.call("[attachment=20]") unless smf
    add.call("[hr]")
    add.call(block.call(first_header), [[0, first]])
    outer_prefix = [second_header, "Cross-forum quoted excerpt"].join(separator) + separator
    nested = outer_prefix + block.call(first_header) + separator + "[/quote]"
    add.call(nested, [[0, second], [decode.call(outer_prefix).bytesize, first]])
    add.call(block.call(old_header), [[0, renamed]])
    if engine == "smf21"
      add.call(block.call(header.call(first, names[0], now, topic_a, true)), [[0, first]])
    end

    # Neither private-mail header shape contains a usable native post ID.
    pm = smf ? "[quote author=Private member link=action=profile;u=#{alice} date=#{now}]" : "[quote=\"Private member\"]"
    add.call(block.call(pm))
    add.call(block.call(header.call(first, names[0], now + 1)))
    add.call(block.call(header.call(first, "Forged attribution", now)))
    add.call(block.call(header.call(first, smf ? "Alias link=msg=#{second}" : "Alias pid='#{second}'", now)))
    add.call(block.call(header.call(ambiguous, ambiguous_name, now + 5)))
    add.call(block.call(header.call(9_000_000, names[0], now)))
    add.call(block.call(header.call(hidden, names[0], now + 3)))
    add.call(block.call(header.call(hidden_thread, names[0], now + 4, hidden_topic)))
    add.call(block.call(header.call(first, names[0], now, topic_b, true))) if smf
    add.call(block.call(first_header, " "))
    add.call("#{first_header}#{separator}Unclosed quote")
    db.update(post_table, post_key, post, body_key.to_sym => raw)
    text = decode.call(raw)
    issues = []
    report = ->(kind, id, reason) { issues << [kind, id, reason] }
    reader = BoardMove::ForumQuoteLinks.new(db, engine)
    references = reader.read(post_id: post, text: text, issue: report)
    check(references == expected, "Native quote offsets or targets changed: #{references.inspect} != #{expected.inspect}")
    check(issues.all? { |kind, id, reason| kind == "quote_ref" && id == post && !reason.match?(/Café|Private member|Forged attribution|9_000_000/) }, "Quote issue disclosed native author or target details")
    %w[author date unavailable Unclosed].each do |detail|
      check(issues.any? { |_, _, reason| reason.include?(detail) }, "Missing generic quote review issue for #{detail}")
    end
    check(issues.any? { |_, _, reason| reason.include?("current display name") }, "Renamed attribution not reviewed")
    check(reader.read(post_id: post, text: text + "x", issue: report).empty?, "Mismatched normalized body produced a quote reference")

    # A name-only quote and an escaped literal must not manufacture a link.
    only_literals = smf ? discussion_target.send(:smf_body, decode.call(block.call(first_header))) : "\\#{block.call(first_header)}"
    db.update(post_table, post_key, post, body_key.to_sym => only_literals)
    count = issues.size
    check(reader.read(post_id: post, text: decode.call(only_literals), issue: report).empty? && issues.size == count, "Literal quote acquired a native reference")

    db.update(post_table, post_key, post, body_key.to_sym => block.call(first_header))
    if smf
      db.query("UPDATE {prefix}settings SET value='0' WHERE variable='enableBBC'")
    else
      db.update("forums", "fid", forum_a, allowmycode: 0)
    end
    disabled = BoardMove::ForumQuoteLinks.new(db, engine)
    check(disabled.read(post_id: post, text: decode.call(block.call(first_header)), issue: report).empty? &&
      issues.any? { |_, _, reason| reason.include?("rendering disabled") }, "Disabled native quote formatter produced a reference")
    check(db.query("SELECT #{visible_key} FROM {prefix}#{post_table} WHERE #{post_key}=#{hidden}").rows == [[0]], "Quote lookup changed native visibility")
  end
  check(db.query("SELECT #{post_key},#{body_key} FROM {prefix}#{post_table} ORDER BY #{post_key}").rows == original &&
    db.query("SELECT COUNT(*) FROM {prefix}#{member_table}").rows == [[0]], "Rollback left quote fixtures")
  puts "#{engine}: stock post quote headers, nested and cross-forum refs, UTF-8/CRLF offsets, code/literal/PM exclusion, attribution/time/topic checks, hidden targets and rollback passed"
ensure
  connection.close
end
