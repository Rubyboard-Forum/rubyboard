require "test_helper"
require "set"

class NativeEditMetadataTest < ActiveSupport::TestCase
  class DatabaseFixture
    Result = Struct.new(:rows)
    attr_reader :updates, :queries

    def initialize(columns:, rows: [])
      @columns, @rows = columns, rows
      @updates, @queries = [], []
    end

    def query(sql)
      @queries << sql
      result = case sql
      when /information_schema\.columns/ then @columns
      when /LIMIT 250 OFFSET 0/ then @rows
      when /SELECT real_name/ then [["MappedEditor"]]
      when /SELECT (post_time|poster_time|dateline) FROM/ then [[100]]
      else []
      end
      Result.new(result)
    end

    def update(table, key, id, fields)
      @updates << [table, key, id, fields]
    end
  end

  class PackageFixture
    attr_reader :rows

    def initialize = @rows = []

    def add(kind, **row) = @rows << row.merge(type: kind)
  end

  AccountsFixture = Struct.new(:ids, :guests) do
    def guest?(row) = guests.include?(row.fetch("author"))
  end

  test "each native source reads visible edit metadata without attributing names or deleted ids" do
    BoardMove::ENGINES.each do |engine|
      smf = engine.start_with?("smf")
      phpbb = engine.start_with?("phpbb")
      db = DatabaseFixture.new(columns: columns(engine), rows: [
        [1, 100, 120, phpbb ? 3 : 0, smf ? "Editor" : 2, engine == "smf20" ? "" : "Reason &amp; date"],
        [2, 100, 130, 0, smf ? "Former" : 999, ""],
        [3, 100, 140, 0, 2, "Excluded post reason"],
        [4, 100, 90, 0, 2, "Invalid date"]
      ])
      package = PackageFixture.new
      BoardMove::NativeEditSource.new(db, engine).export(package, posts: Set[1, 2, 4], members: Set[2])
      edits = package.rows.select { |row| row[:type] == "edit" }
      assert_equal [1, 2], edits.pluck(:post), engine
      assert_equal [120, phpbb ? 3 : 1], edits.first.values_at(:time, :count), engine
      if smf
        refute edits.first.key?(:editor), engine
      else
        assert_equal 2, edits.first[:editor], engine
      end
      refute edits.last.key?(:editor), engine
      expected_reason = engine == "mybb18" ? "Reason &amp; date" : "Reason & date"
      if engine == "smf20"
        refute edits.first.key?(:reason), engine
      else
        assert_equal expected_reason, edits.first[:reason], engine
      end
      refute_includes package.rows.to_json, "Excluded post reason", engine
      assert package.rows.any? { |row| row[:type] == "issue" && row[:kind] == "edit" && row[:id] == 4 }, engine
      assert package.rows.any? { |row| row[:type] == "issue" && row[:kind] == "edit_editor" && row[:id] == 2 }, engine
    end
  end

  test "every native target maps the latest verified editor and reports unsupported fields" do
    accounts = AccountsFixture.new({ 2 => 22, 3 => 33 }, Set.new)
    BoardMove::ENGINES.each do |engine|
      db = DatabaseFixture.new(columns: columns(engine))
      target = BoardMove::NativeEditTarget.new(db, engine)
      target.add("type" => "edit", "post" => 7, "time" => 130, "count" => 2, "editor" => 2, "reason" => "Latest & date")
      target.add("type" => "edit", "post" => 7, "time" => 120, "count" => 1, "editor" => 3, "reason" => "Earlier reason")
      issues = []
      target.apply!(posts: { 7 => 70 }, accounts: accounts, issues: issues)
      table, key, post, update = db.updates.sole
      assert_equal 70, post, engine
      case engine
      when /phpbb/
        assert_equal ["posts", "post_id"], [table, key]
        assert_equal({ "post_edit_user" => 22, "post_edit_time" => 130, "post_edit_count" => 3,
          "post_edit_reason" => "Latest &amp; date" }, update, engine)
      when /smf/
        assert_equal ["messages", "id_msg"], [table, key]
        assert_equal ["MappedEditor", 130], update.values_at("modified_name", "modified_time"), engine
        if engine == "smf20"
          refute update.key?("modified_reason")
          assert_includes issues.pluck("kind"), "edit_reason"
        else
          assert_equal "Latest &amp; date", update["modified_reason"]
        end
        assert_includes issues.pluck("kind"), "edit_count"
        assert_includes issues.pluck("kind"), "edit_editor"
      when "mybb18"
        assert_equal ["posts", "pid"], [table, key]
        assert_equal({ "edituid" => 22, "edittime" => 130, "editreason" => "Latest & date" }, update)
        assert_includes issues.pluck("kind"), "edit_count"
      end
      assert_includes issues.pluck("kind"), "edit"
    end
  end

  test "unknown phpBB editor does not become the post author and unsafe references fail closed" do
    accounts = AccountsFixture.new({ 2 => 22, 5 => 55 }, Set[5])
    db = DatabaseFixture.new(columns: columns("phpbb33"))
    target = BoardMove::NativeEditTarget.new(db, "phpbb33")
    target.add("type" => "edit", "post" => 7, "time" => 120, "count" => 1, "editor" => 2)
    target.add("type" => "edit", "post" => 7, "time" => 130, "count" => 1, "reason" => "Unknown editor's reason")
    issues = []
    target.apply!(posts: { 7 => 70 }, accounts: accounts, issues: issues)
    assert_empty db.updates
    assert_match(/attributes unknown editors/, issues.sole.fetch("reason"))

    [
      { "post" => 8, "time" => 120, "count" => 1 },
      { "post" => 7, "time" => 99, "count" => 1 },
      { "post" => 7, "time" => 120, "count" => 1, "editor" => 999 },
      { "post" => 7, "time" => 120, "count" => 1, "editor" => 5 }
    ].each do |row|
      target = BoardMove::NativeEditTarget.new(db, "phpbb33")
      target.add(row.merge("type" => "edit"))
      assert_raises(BoardTransfer::Invalid) { target.apply!(posts: { 7 => 70 }, accounts: accounts, issues: []) }
    end
    assert_empty db.updates
  end

  test "overlong native reason never truncates the text or invents a reason" do
    accounts = AccountsFixture.new({ 2 => 22 }, Set.new)
    db = DatabaseFixture.new(columns: columns("mybb18"))
    target = BoardMove::NativeEditTarget.new(db, "mybb18")
    target.add("type" => "edit", "post" => 7, "time" => 120, "count" => 1, "editor" => 2, "reason" => "é" * 151)
    issues = []
    target.apply!(posts: { 7 => 70 }, accounts: accounts, issues: issues)
    assert_equal({ "edituid" => 22, "edittime" => 120 }, db.updates.sole.last)
    assert_equal "edit_reason", issues.sole.fetch("kind")
  end

  private

  def columns(engine)
    integers, reason = case engine
    when /phpbb/ then [%w[post_edit_user post_edit_time post_edit_count], "post_edit_reason"]
    when /smf/ then [%w[modified_time modified_name], engine == "smf20" ? nil : "modified_reason"]
    else [%w[edittime edituid], "editreason"]
    end
    rows = integers.map { |name| [name, nil, nil] }
    rows << [reason, engine == "mybb18" ? 150 : 255, "utf8mb4"] if reason
    rows
  end
end
