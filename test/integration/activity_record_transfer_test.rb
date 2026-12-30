require "test_helper"
require "open3"

class ActivityRecordTransferTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @smf20 = daily("smf20", "a", 1, "0000-00-00")
    @smf21 = daily("smf21", "b", 1, "2024-02-29")
    @mybb = totals(1, 0)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "staged import archives encrypted daily counts and cumulative snapshots without changing live totals" do
    rows = [@smf20, @smf21, totals(2, 4_294_967_295), @mybb]
    source = write_source(rows, captured: true)
    report = BoardMove::Inventory.report(source)
    assert_equal({ "daily" => 2, "totals" => 2, "catalogs" => 3 }, report[:activity_records])
    assert_equal({ "log_activity" => 1 }, report.dig(:table_review, :partial_mapping))
    expected = [
      { catalog: "c" * 32, engine: "mybb18", kind: "totals", rows: 2 },
      { catalog: "a" * 32, engine: "smf20", kind: "daily", rows: 1 },
      { catalog: "b" * 32, engine: "smf21", kind: "daily", rows: 1 }
    ]
    assert_equal expected, report[:activity_catalogs]
    text, error, status = Open3.capture3(RbConfig.ruby, Rails.root.join("bin/forum-move").to_s, "inspect", source.to_s)
    assert status.success?, error
    assert_equal expected.as_json, JSON.parse(text)["activity_catalogs"]
    private_data_absent(text)

    trial = BoardMove::Import.new(source, source: "photos")
    assert_no_difference %w[Forum.count ImportedActivityRecord.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::StagedImport.new(source, source: "photos").resume!(apply: trial.approval, batch_size: 1)
    assert_equal 1, Member.count
    assert_equal 1, Topic.count
    assert_equal 1, Post.count
    assert_equal 1, Member.sole.posts.count
    receipt = MoveReceipt.sole
    assert_equal 4, receipt.retained("activity_record")
    assert_equal({ "daily" => 2, "totals" => 2 }, receipt.outcomes.dig("activity_record", "kinds"))
    assert_equal report[:table_review], receipt.review
    private_data_absent(receipt.as_json.to_json)
    assert_equal rows, ImportedActivityRecord.order(:id).map(&:transfer_row)
    ImportedActivityRecord.find_each do |record|
      assert_predicate record, :readonly?
      assert record.encrypted_attribute?(:fields)
      private_data_absent(record.fields_before_type_cast)
    end
    destination = export
    assert_equal rows, read_activity(destination)
    assert_equal 4, BoardMove::Inventory.report(destination).dig(:table_review, :partial_mapping, "imported_activity_records")
    assert_equal({ matched: 4, missing: 0, added: 0 }, compare(source, destination))
  end

  test "archived snapshots alone do not claim a fresh native read" do
    source = write_source([@mybb], engine: "mybb18")
    report = BoardMove::Inventory.report(source)
    assert_equal({ "stats" => 1 }, report.dig(:table_review, :no_mapping))
    import(source, "albums")
    assert_equal report[:table_review], MoveReceipt.sole.review
  end

  test "native inventories mark only opted-in source statistics tables" do
    db = Struct.new(:table_names) do
      def query(*) = Struct.new(:rows).new([[1]])
    end.new(%w[stats log_activity settings posts members])
    collector = Struct.new(:engine, :captured) do
      def add(_type, **record)
        captured << record[:table] if record[:activity_captured]
      end
    end
    old = ENV["PRESERVE_ACTIVITY"]
    %w[yes no].each do |choice|
      ENV["PRESERVE_ACTIVITY"] = choice
      { "smf20" => ["log_activity"], "smf21" => ["log_activity"], "mybb18" => ["stats"], "phpbb33" => [] }.each do |engine, expected|
        package = collector.new(engine, [])
        BoardMove::Inventory.native(package, db)
        assert_equal choice == "yes" ? expected : [], package.captured
      end
    end
  ensure
    ENV["PRESERVE_ACTIVITY"] = old
  end

  test "cross-batch ordinals survive shuffled package order and duplicate archives export once" do
    rows = (1..52).map { |id| totals(id, (id - 1) * 86_400) }
    other = @mybb.merge("catalog" => "d" * 32)
    import(write_source(rows + [other]), "a")
    import(write_source(rows.reverse), "b")
    assert_equal 105, ImportedActivityRecord.count
    assert_equal rows + [other], read_activity(export)
    changed = @mybb.merge("fields" => @mybb["fields"].merge("numusers" => 7))
    [rows.take(51), [changed] + rows.drop(1)].each do |bad|
      assert_no_difference %w[ImportedActivityRecord.count Forum.count MoveReceipt.count] do
        error = assert_raises(BoardMove::Invalid) { import(write_source(bad), "conflict") }
        assert_match(/Conflicting activity catalogs/, error.message)
      end
    end
  end

  test "content comparison detects differing dates, totals, engines and catalogs without exposing them" do
    original = write_source([@smf21, @mybb])
    reordered = @smf21.merge("fields" => @smf21["fields"].to_a.reverse.to_h)
    assert_equal 2, compare(original, write_source([@mybb, reordered]))[:matched]
    changes = [@smf21.merge("engine" => "smf20"), @smf21.merge("catalog" => "e" * 32)]
    { "date" => "2024-03-01", "hits" => 0, "topics" => 1, "registers" => 1, "most_on" => 1 }.each do |key, value|
      changes << @smf21.merge("fields" => @smf21["fields"].merge(key => value))
    end
    changes.each do |after|
      assert_equal({ matched: 1, missing: 1, added: 1 }, compare(original, write_source([after, @mybb])))
    end
    changed = @mybb.merge("fields" => @mybb["fields"].merge("numposts" => 1))
    assert_equal 1, compare(original, write_source([changed, @smf21]))[:missing]
  end

  test "repeated or misordered native keys and inconsistent catalogs abort every read" do
    cases = [
      [@smf21, @smf21], [@smf21, @smf21.merge("id" => 2)],
      [@smf21, daily("smf21", "b", 2, "2024-02-28")], [totals(1, 23), totals(2, 22)],
      [@mybb, totals(2, 0)], [@mybb, totals(3, 300)], [totals(2, 300)],
      [@smf21, daily("smf20", "b", 2, "2024-03-01")],
      [@mybb.merge("kind" => "daily")], [@mybb.merge("fields" => @mybb["fields"].except("dateline"))],
      [@mybb.merge("fields" => @mybb["fields"].merge("numusers" => -1))]
    ]
    cases.each do |bad|
      source = write_source(bad)
      error = assert_raises(BoardMove::Invalid) { BoardMove::Inventory.report(source) }
      private_data_absent(error.message)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(source, source: "bad").run }
      assert_raises(BoardMove::Invalid) { BoardMove::ContentComparison.compare(source, source) }
    end
    assert_empty ImportedActivityRecord.all
    assert_empty Forum.all
  end

  private

  def daily(engine, catalog, id, date)
    { "type" => "activity_record", "engine" => engine, "kind" => "daily", "catalog" => catalog * 32,
      "id" => id, "fields" => { "date" => date, "hits" => 16_777_215, "topics" => 42, "posts" => 900,
        "registers" => 53, "most_on" => 65_535 } }
  end

  def totals(id, dateline)
    { "type" => "activity_record", "engine" => "mybb18", "kind" => "totals", "catalog" => "c" * 32,
      "id" => id, "fields" => { "dateline" => dateline, "numusers" => 21_320, "numthreads" => 200_300,
        "numposts" => 4_294_967_295 } }
  end

  def private_data_absent(value)
    refute_match(/0000-00-00|2024-02-29|16777215|4294967295|numthreads|dateline|most_on/, value)
  end

  def compare(before, after)
    result = BoardMove::ContentComparison.compare(before, after)
    private_data_absent(result.to_json)
    result.fetch(:comparisons).fetch("activity_record")
  end

  def import(path, source)
    trial = BoardMove::Import.new(path, source: source)
    trial.run
    BoardMove::Import.new(path, source: source).run(apply: trial.approval)
  end

  def folder = @root.join(SecureRandom.hex(8)).tap { |directory| directory.mkdir(0o700) }

  def read_activity(path)
    records = []
    BoardMove::Package.new(path).each { |row| records << row if row["type"] == "activity_record" }
    records
  end

  def export
    folder.tap { |path| BoardMove::Export.run(path) }
  end

  def write_source(rows, captured: false, engine: "smf21")
    target = folder
    stamp = Time.utc(2025, 6, 8).to_i
    BoardMove::Package.new(target).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, engine)
        records.add("forum", id: 8, name: "Club")
        records.add("topic", id: 5, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 3, author: 17, name: "Marta", time: stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 4, name: "Club", position: 1)
      out.add("branch", id: 8, section: 4, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: "active")
      marker = captured ? { activity_captured: true } : {}
      out.add("table", table: engine == "mybb18" ? "stats" : "log_activity", rows: 1, **marker)
      rows.each { |record| out.add("activity_record", **record.except("type")) }
    end
    target
  end
end
