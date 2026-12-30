require "test_helper"

class ForumRuleTransferTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @original = { "rules" => "<em>Staff wording</em>\r\n[quote]Cámara[/quote]", "rulestitle" => "Private title", "rulestype" => 0 }
    @published = { "mode" => "page", "body" => "Credit the photographer.", "title" => "Our rules", "link" => "" }
    @draft = @published.merge("body" => "Unpublished correction")
    @row = { "type" => "forum_rule", "engine" => "mybb18", "scope" => "discussion", "origin_id" => 42,
      "forum" => 42, "original" => @original, "label" => "Darkroom", "presentation" => @published, "prepared" => @draft }
    @category = @row.except("prepared").merge("scope" => "category", "forum" => 0, "origin_id" => 4,
      "label" => "Album", "presentation" => nil)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a stopped staged move preserves the exact private evidence, proposals and references" do
    path = write_source("before", [@row, @category])
    report = BoardMove::Inventory.report(path)
    assert_equal({ "discussion" => 1, "category" => 1 }, report.fetch(:forum_rules))
    refute_match(/Private title|Staff wording|Credit the photographer|Unpublished correction/, report.to_json)
    trial = BoardMove::Import.new(path, source: "photos")
    assert_no_difference %w[Forum.count ForumRule.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "photos").resume!(apply: trial.approval, batch_size: 1)
    assert_equal 2, MoveReceipt.sole.retained("forum_rule")
    assert_equal 2, ForumRule.count
    entry = ForumRule.find_by!(origin_id: 42)
    assert_equal "Darkroom", entry.forum.name
    assert_not_equal 42, entry.forum_id
    refute entry.public?
    assert_equal @original, entry.original
    assert_equal @draft, entry.prepared_presentation
    assert_equal @published, entry.pending_presentation
    assert_nil ForumRule.find_by!(origin_id: 4).forum
    refute_includes entry.original_before_type_cast, "Staff wording"
    refute_includes entry.prepared_presentation_before_type_cast, "Unpublished correction"
    before = export("held")
    verify(path, before, 2)
    entry.publish!
    assert_equal @draft, entry.published_presentation
    assert_nil entry.prepared_presentation
    after = export("changed")
    verify(path, after, 1)
    entry.withdraw!
    archived = rule_rows(export("archived")).find { |r| r["origin_id"] == 42 }
    assert_nil archived["presentation"]
    assert_equal @original, archived["original"]
  end

  test "a move from two communities does not merge equally numbered forums or detached originals" do
    two = @row.merge("forum" => 73, "label" => "Library", "original" => @original.merge("rules" => "Return books"))
    detached = @category.merge("original" => @original.merge("rules" => "Other club"))
    path = write_source("merged", [@row, two, @category, detached])
    trial = BoardMove::Import.new(path, source: "merged")
    trial.run
    BoardMove::Import.new(path, source: "merged").run(apply: trial.approval)
    assert_equal 4, ForumRule.count
    assert_equal 2, ForumRule.where(forum_id: nil).count
    assert_equal "Return books", ForumRule.find_by!(forum: Forum.find_by!(name: "Library")).original["rules"]
    verify(path, export("again"), 4)
    swapped = write_source("swapped", [two.merge("forum" => 42), @row.merge("forum" => 73), @category, detached])
    verify(path, swapped, 2)
  end

  test "an orphan or a duplicate fails both inspection and rehearsal without changing local records" do
    [[@row.merge("forum" => 100)], [@row, @row], [@category.merge("presentation" => @published)]].each_with_index do |rows, i|
      path = write_source("missing#{i}", rows)
      assert_raises(BoardMove::Invalid) { BoardMove::Inventory.report(path) }
      assert_no_difference %w[Forum.count ForumRule.count Category.count Member.count MoveReceipt.count] do
        assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "broken").run }
      end
    end
  end

  test "a local rule and unfinished changes are independently portable" do
    forum = Category.create!(name: "Club").forums.create!(name: "Prints")
    forum.start_topic(create_member, "Club news", "Welcome")
    rules = ForumRule.for_new_rule(forum)
    rules.prepare!(@published)
    start = rule_rows(export("local_draft")).sole
    assert_equal({}, start["original"])
    assert_equal @published, start["prepared"]
    assert_nil start["presentation"]
    rules.publish!
    rules.prepare!(@draft)
    edited = rule_rows(export("local_edited")).sole
    assert_equal @published, edited["presentation"]
    assert_equal @draft, edited["prepared"]
  end

  private

  def verify(first, second, matches)
    summary = BoardMove::ContentComparison.compare(first, second)
    result = summary.fetch(:comparisons).fetch("forum_rule")
    assert_equal matches, result[:matched]
    assert_equal result[:missing], result[:added]
    refute_match(/Staff wording|Private title|Unpublished correction/, summary.to_json)
  end

  def folder(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def rule_rows(path)
    rows = []
    BoardMove::Package.new(path).each { |row| rows << row if row["type"] == "forum_rule" }
    rows
  end

  def export(name)
    path = folder(name)
    BoardMove::Export.run(path)
    path
  end

  def write_source(name, rows)
    path = folder(name)
    stamp = Time.utc(2025, 6, 8).to_i
    BoardMove::Package.new(path).write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "mybb18")
        { 42 => "Darkroom", 73 => "Library" }.each do |id, title|
          records.add("forum", id: id, name: title)
          records.add("topic", id: id, title: "Lakeside walk", pinned: false, locked: false)
          records.add("post", id: id, author: 17, name: "Marta", time: stamp, body: "Evening")
        end
        records.finish
      end
      out.add("section", id: 4, name: "Club", position: 1)
      [42, 73].each { |id| out.add("branch", id: id, section: 4, parent: 0, position: id, description: "", access: "staff") }
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: "active")
      rows.each { |row| out.add("forum_rule", **row.except("type")) }
    end
    path
  end
end
