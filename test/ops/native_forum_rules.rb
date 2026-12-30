#!/usr/bin/env ruby
# Isolated Unix socket board with no live data. Copies one schema, never data.
# DISPOSABLE_TEST=yes TEMPLATE_PREFIX=phpbb_ ruby test/ops/native_forum_rules.rb phpbb33
require "securerandom"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/history_record"
require_relative "../../lib/board_move/native_forum_rules"

class RuleHistory
  attr_reader :records
  def initialize(engine)
    @engine, @records, @origin = engine, [], SecureRandom.hex(16)
  end

  def prepared? = true
  def forum_rules? = @records.any?

  def save_forum_rule(row:, signature:)
    @records << BoardMove::ProtectedForumRule.build(row, engine: @engine, signature: signature,
      origin: @origin, index: @records.length + 1)
  end

  def each_forum_rule
    return enum_for(__method__) unless block_given?
    @records.each { |head| yield BoardMove::ProtectedForumRule.read(head), head.dig("data", "signature") }
  end
end

class RulePackage < Array
  def add(kind, **fields)
    raise "Invalid rule package output" unless kind == "forum_rule" && !fields.key?("type")
    self << BoardMove::ForumRuleRecord.validate!(fields.merge("type" => kind))
  end
end

class RuleTest
  def initialize(db, engine)
    @db, @engine = db, engine
    @smf, @mybb = engine.start_with?("smf"), engine == "mybb18"
    @table, @key, @name, @body = if @smf
      %w[boards id_board name]
    elsif @mybb
      %w[forums fid name rules]
    else
      %w[forums forum_id forum_name forum_rules]
    end
    @issues = []
    @adapter = adapter(db)
  end

  def adapter(db)
    BoardMove::NativeForumRules.new(db, @engine, issue: ->(kind, id, reason) {
      raise "Sensitive warning" unless kind == "forum_rule" && id.is_a?(Integer) && !reason.include?("PRIVATE")
      @issues << [id, reason]
    })
  end

  def create(**extras)
    standard = if @smf
      { id_cat: 1, name: "Club", description: "", member_groups: "" }
    elsif @mybb
      { name: "Club", type: "f", active: 0, open: 0, allowhtml: 0, allowmycode: 0,
        password: SecureRandom.hex(16), rules: "", description: "", parentlist: "" }
    else
      { forum_type: 1, forum_name: "Club", forum_desc: "", forum_parents: "",
        forum_rules: "", forum_status: 1, forum_password: SecureRandom.hex(16) }
    end
    @db.insert(@table, standard.merge(extras))
  end

  def get(id, key)
    @db.query("SELECT #{key} FROM {prefix}#{@table} WHERE #{@key}=#{id}").rows.fetch(0).fetch(0)
  end

  def export(ids, history = RuleHistory.new(@engine))
    result = RulePackage.new
    @adapter.export(result, forums: ids.to_set, history: history)
    result
  end

  def rejected
    yield
    raise "Accepted invalid forum rule operation"
  rescue BoardMove::Invalid
  end

  def original
    { "rules" => "<em>PRIVATE &amp; text</em>", "rulestitle" => "Title", "rulestype" => 0 }
  end

  def preview(mode)
    { "mode" => mode, "title" => mode == "link" ? "" : "Guide <&>",
      "body" => mode == "link" ? "" : "Review [img]X[/img] 😊\n<&> https://example.test/ :)",
      "link" => mode == "link" ? "https://example.test/?a=1&b=2#guide" : "" }
  end

  def rule(id, mode)
    { "type" => "forum_rule", "scope" => "discussion", "forum" => id, "origin_id" => id,
      "label" => "Guide", "engine" => "mybb18", "original" => original,
      "presentation" => mode && preview(mode), "prepared" => preview("compose") }
  end

  def apply(rows, map, adapter = @adapter)
    history = RuleHistory.new(@engine)
    adapter.apply(rows, forums: map, history: history)
    history
  end

  def raw
    ENV["PRESERVE_FORUM_RULES"] = "no"
    return if @smf
    fields = @mybb ? original : { "forum_rules" => "<r>PRIVATE</r>", "forum_rules_link" => "relative.php?a=1",
      "forum_rules_uid" => "e8134da2", "forum_rules_bitfield" => "QQ==", "forum_rules_options" => 5 }
    fields = fields.transform_keys(&:to_sym)
    discussion = create(**fields)
    dropped = create(**fields)
    category = create(**fields, **(@mybb ? { type: "c" } : { forum_type: 0 }))
    redirect = create(**fields, **(@mybb ? { linkto: "/old" } : { forum_type: 2, forum_link: "/old" }))
    empty = create
    key = @mybb ? "rulestype" : "forum_rules_options"
    options = create(key.to_sym => get(empty, key).zero? ? 7 : 0)
    ids = [discussion, empty, options]
    raise "Read raw source without permission" unless export(ids).empty?
    ENV["PRESERVE_FORUM_RULES"] = "yes"
    output = export(ids)
    raise "Wrong source scope" unless output.map { |r| r["origin_id"] } == [discussion, category, redirect, options] &&
      output.map { |r| r["scope"] } == %w[discussion category redirect discussion] &&
      output.map { |r| r["forum"] } == [discussion, 0, 0, options] && @issues.any? { |id, _| id == dropped }
    raise "Changed original" unless output.first["original"] == fields.transform_keys(&:to_s) &&
      output.all? { |r| r["presentation"].nil? }
    ENV["PRESERVE_FORUM_RULES"] = "no"
  end

  def restored
    ENV["RESTORE_FORUM_RULES"] = "yes"
    modes = %w[inline link page compose forum]
    rows = (1..33).map { |i| rule(i, modes[i-1]) }
    rows << rule(34, @mybb ? "compose" : "inline")
    rows.last["presentation"]["body"] = "<" * 65_535
    rows << rule(35, "link")
    rows.last["presentation"]["link"] += "a" * 250
    map = rows.to_h { |row| [row["forum"], create] }
    rows << rule(36, nil).except("prepared").merge("scope" => "category", "forum" => 0)
    history = apply(rows, map)
    expected = rows.map { |row| row.merge("forum" => map.fetch(row["forum"], 0)) }
    raise "Lost protected records" unless export(map.values, history) == expected
    raise "Missing approval" unless @adapter.approval_input.first == true
    map.each do |i, id|
      next if @smf
      body = get(id, @body)
      raise "Original leaked into display" if body.include?("PRIVATE")
      if @mybb && [3, 4, 5].include?(i)
        mode = rows[i-1]["presentation"]
        raise "Changed MyBB display" unless get(id, "rulestype") == { 3=>2, 4=>3, 5=>1 }.fetch(i) &&
          CGI.unescapeHTML(get(id, "rulestitle")) == mode["title"] &&
          CGI.unescapeHTML(body) == mode["body"] && !body.match?(/[<>:\[\]]/)
      elsif !@mybb && i == 1
        mode = rows.first["presentation"]
        raise "Invalid phpBB formatter" unless get(id, "forum_rules_options").zero? &&
          body.start_with?("<t>") == %w[phpbb32 phpbb33].include?(@engine)
        result = CGI.unescapeHTML(body.delete_prefix("<t>").delete_suffix("</t>").gsub("<br/>", ""))
        raise "Changed phpBB display" unless result == [mode["title"], mode["body"]].join("\n")
      elsif !@mybb && i == 2
        raise "Lost link query" unless get(id, "forum_rules_link") == "https://example.test/?a=1&amp;b=2#guide"
      else
        raise "Unexpected publication" unless body.empty? && (@mybb || get(id, "forum_rules_link").empty?)
      end
    end

    # Simulation of a later native admin edit. Do not recover old text or
    # a previously accepted presentation from an ambiguous mapping.
    primary = map.fetch(@mybb ? 4 : 1)
    history.records << history.records.last(3).first
    ambiguous = map.fetch(34)
    @db.update(@table, @key, primary, (@smf ? @name : @body) => "Edited")
    @db.update(@table, @key, map.fetch(32), @name => "Reused")
    @db.query("DELETE FROM {prefix}#{@table} WHERE #{@key}=#{map.fetch(33)}")
    output = export(map.values - [map.fetch(31)], history)
    raise "Restored ambiguous, excluded or missing discussion" if
      output.any? { |r| [ambiguous, *map.values_at(31, 32, 33)].include?(r["forum"]) }
    edited = output.find { |r| r["forum"] == primary }
    raise "Stale rule restored" unless @smf ? edited.nil? :
      edited["original"][@body] == "Edited" && !edited["presentation"] && !edited.key?("prepared")
    unless @smf
      @db.update(@table, @key, primary, @body => "")
      cleared = export(map.values, history).find { |r| r["forum"] == primary }
      raise "Cleared rule republished" if cleared && (cleared["presentation"] || cleared["original"][@body] != "")
    end
  end

  def safeguards
    candidate = rule(7, @mybb ? "compose" : "inline")
    target = create
    map = { 7 => target }
    ENV["RESTORE_FORUM_RULES"] = "no"
    history = apply([candidate], map)
    raise "Missed opt-out" unless @smf || get(target, @body).empty?
    raise "Lost review" unless export([target], history) == [candidate.merge("forum" => target)]
    off = @adapter.approval_input
    ENV["RESTORE_FORUM_RULES"] = "yes"
    rejected { apply([candidate], {}) }
    rejected { apply([candidate], { 7 => "1" }) }
    rejected { apply([candidate, candidate], map) }
    invalid = rule(7, "link")
    invalid["presentation"]["link"] = "https://member:secret@example.test/"
    rejected { apply([invalid], map) }
    released = @smf ? { member_groups: "1" } : @mybb ? { active: 1 } : { forum_status: 0 }
    rejected { apply([candidate], { 7 => create(**released) }) }
    apply([candidate], { 7 => create })
    raise "Choice not approved" if @adapter.approval_input == off
    stable = @adapter.approval_input
    apply([candidate], { 7 => create })
    raise "Approval depends on generated values" unless @adapter.approval_input == stable
    return if @smf

    unless @mybb
      zero = rule(7, "inline")
      zero["presentation"].merge!("title" => "", "body" => "0")
      forum = create
      record = apply([zero], { 7 => forum })
      raise "PHP suppresses zero" unless get(forum, @body) == "&#48;" &&
        export([forum], record) == [zero.merge("forum" => forum)]
    end

    rejected { apply([candidate], { 7 => create(@body.to_sym => "Existing") }) }
    changed = @db.dup
    body = @body
    changed.define_singleton_method(:update) do |table, key, id, fields|
      super(table, key, id, fields.merge(body => "Unexpected"))
    end
    rejected { apply([candidate], map, adapter(changed)) }
  end
end

engine = ARGV.fetch(0)
abort "Choose a disposable test" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(engine)
socket, template = ENV.fetch("DB_SOCKET"), ENV.fetch("TEMPLATE_PREFIX")
abort "Use a local socket and template prefix" unless socket.start_with?("/") && File.socket?(socket) &&
  /\A[a-zA-Z0-9_]{1,32}\z/.match?(template)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, "rules#{SecureRandom.hex(8)}_")
abort "Prefix already used" unless db.table_names.empty?
table = engine.start_with?("smf") ? "boards" : "forums"
begin
  db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
  created = true
  db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  db.snapshot(write: true) do
    test = RuleTest.new(db, engine)
    test.raw
    test.restored
    test.safeguards
  end
  raise "Trial retained changes" unless db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows == [[0]]
  puts "#{engine} passed native forum rules, presentation, protected return and change detection"
ensure
  db.query("DROP TABLE {prefix}#{table}") if created
  connection.close
end
