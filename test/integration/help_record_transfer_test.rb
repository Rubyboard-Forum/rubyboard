require "test_helper"

class HelpRecordTransferTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @section = { "type" => "help_record", "engine" => "mybb18", "catalog" => "a" * 32,
      "kind" => "section", "id" => 1, "language_pack" => true,
      "fields" => { "name" => "Private guide", "description" => "Original text", "enabled" => 0,
        "usetranslation" => 1, "disporder" => 12 } }
    @doc = @section.merge("kind" => "document", "language_pack" => false, "fields" => @section["fields"].merge(
      "sid" => 1, "name" => "Darkroom", "document" => "<em>Staff wording</em>\r\n[quote]Cámara 🌅[/quote]",
      "usetranslation" => 0, "enabled" => 1))
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "staged import archives encrypted inert evidence and exports it exactly" do
    orphan = @doc.deep_dup
    orphan["id"] = 9
    orphan["fields"]["sid"] = 19
    rows = [@doc, @section, orphan]
    path = write_source(rows, captured: true)
    report = BoardMove::Inventory.report(path)
    assert_equal({ "section" => 1, "document" => 2, "language_pack" => 1, "catalogs" => 1 }, report[:help_records])
    assert_equal({ "helpdocs" => 2, "helpsections" => 1 }, report.dig(:table_review, :partial_mapping))
    trial = BoardMove::Import.new(path, source: "photos")
    assert_no_difference %w[Forum.count ImportedHelpRecord.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "photos").resume!(apply: trial.approval, batch_size: 1)
    receipt = MoveReceipt.sole
    assert_equal 3, receipt.retained("help_record")
    assert_equal report[:table_review], receipt.review
    assert_equal 3, ImportedHelpRecord.count
    entry = ImportedHelpRecord.find_by!(kind: "document", origin_id: 1)
    assert_equal @doc, entry.transfer_row
    refute entry.language_pack?
    assert ImportedHelpRecord.find_by!(kind: "section").language_pack?
    assert_raises(ActiveRecord::ReadOnlyRecord) { entry.update!(fields: @doc["fields"].merge("document" => "Changed")) }
    ImportedHelpRecord.find_each { |record| private_text_absent(record.fields_before_type_cast) }
    refute Post.where("body LIKE ?", "%Staff wording%").exists?
    private_text_absent(receipt.as_json.to_json)
    private_text_absent(report.to_json)
    destination = export
    assert_equal rows, read_help(destination)
    assert_equal 3, BoardMove::Inventory.report(destination).dig(:table_review, :partial_mapping, "imported_help_records")
    assert_equal({ matched: 3, missing: 0, added: 0 }, compare(path, destination))
  end

  test "protected help alone does not claim capture of live MyBB tables" do
    source = write_source([@section, @doc])
    report = BoardMove::Inventory.report(source)
    assert_equal({ "helpdocs" => 1, "helpsections" => 1 }, report.dig(:table_review, :no_mapping))
    import(source, "darkroom")
    assert_equal report[:table_review], MoveReceipt.sole.review
  end

  test "separate catalogs reuse IDs without merging and exact repeated catalogs export once" do
    other = @doc.deep_dup
    other["catalog"] = "b" * 32
    other["fields"]["sid"] = 0
    import(write_source([@section, @doc, other]), "a")
    import(write_source([@doc, @section]), "b")
    assert_equal 5, ImportedHelpRecord.count
    assert_equal 2, ImportedHelpRecord.where(source: "b").count
    assert_equal [@section, @doc, other], read_help(export)
    edited = @doc.deep_dup
    edited["fields"]["enabled"] = 0
    [[@section], [@section, edited]].each do |rows|
      assert_no_difference %w[ImportedHelpRecord.count Forum.count MoveReceipt.count] do
        error = assert_raises(BoardMove::Invalid) { import(write_source(rows), "conflict") }
        assert_match(/Conflicting help catalogs/, error.message)
      end
    end
  end

  test "comparison binds catalog, section, native ID and exact fields, independent of hash order" do
    before = write_source([@section, @doc])
    reordered = @doc.merge("fields" => @doc["fields"].to_a.reverse.to_h)
    assert_equal 2, compare(before, write_source([reordered, @section]))[:matched]
    [@doc.merge("id" => 2), @doc.merge("catalog" => "c" * 32),
      *{ "name" => "Renamed", "sid" => 2, "enabled" => 0, "disporder" => 3,
         "description" => "", "document" => "Updated" }.map { |key, value| @doc.merge("fields" => @doc["fields"].merge(key => value)) }].each do |change|
      assert_equal({ matched: 1, missing: 1, added: 1 }, compare(before, write_source([@section, change])))
    end
  end

  test "empty, multilingual and maximum size documents retain exact field bytes" do
    record = @doc.deep_dup
    record["fields"].merge!("name" => "🌄" * 120, "description" => "\0" * 65_535, "document" => "\x01" * 65_535,
      "enabled" => -128, "disporder" => 65_535, "sid" => 65_535)
    blank = @doc.merge("id" => 65_535, "fields" => @doc["fields"].merge("name" => "", "document" => ""))
    import(write_source([record, blank]), "maximum")
    assert_equal [record, blank], read_help(export)
  end

  test "malformed and duplicate keys stop inventory and import" do
    invalid = [@doc.merge("catalog" => "g" * 32), @doc.merge("kind" => "section"), @doc.merge("id" => 0),
      @doc.merge("engine" => "rubyboard"), @doc.merge("language_pack" => true), @doc.merge("extra" => "unsafe")]
    { "sid" => -1, "enabled" => "1", "usetranslation" => 128, "disporder" => 65_536,
      "name" => "a" * 121, "document" => "é" * 32_768, "description" => nil, "extra" => "private" }.each do |key, value|
      invalid << @doc.merge("fields" => @doc["fields"].merge(key => value))
    end
    invalid << @doc
    invalid.each do |bad|
      source = write_source([@doc, bad])
      error = assert_raises(BoardMove::Invalid) { BoardMove::Inventory.report(source) }
      private_text_absent(error.message)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(source, source: "bad").run }
    end
    assert_empty ImportedHelpRecord.all
    assert_empty Forum.all
  end

  private

  def private_text_absent(value)
    refute_match(/Private guide|Darkroom|Original text|Staff wording/, value)
  end

  def compare(before, after)
    result = BoardMove::ContentComparison.compare(before, after)
    private_text_absent(result.to_json)
    result.fetch(:comparisons).fetch("help_record")
  end

  def import(path, source)
    trial = BoardMove::Import.new(path, source: source)
    trial.run
    BoardMove::Import.new(path, source: source).run(apply: trial.approval)
  end

  def folder = @root.join(SecureRandom.hex(8)).tap { |directory| directory.mkdir(0o700) }

  def read_help(path)
    records = []
    BoardMove::Package.new(path).each { |row| records << row if row["type"] == "help_record" }
    records
  end

  def export
    folder.tap { |path| BoardMove::Export.run(path) }
  end

  def write_source(rows, captured: false)
    target = folder
    stamp = Time.utc(2025, 6, 8).to_i
    BoardMove::Package.new(target).write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "mybb18")
        records.add("forum", id: 8, name: "Club")
        records.add("topic", id: 5, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 3, author: 17, name: "Marta", time: stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 4, name: "Club", position: 1)
      out.add("branch", id: 8, section: 4, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: "active")
      { "helpdocs" => "document", "helpsections" => "section" }.each do |table, kind|
        capture = captured ? { help_captured: true } : {}
        out.add("table", table: table, rows: rows.count { |row| row["kind"] == kind }, **capture)
      end
      rows.each { |row| out.add("help_record", **row.except("type")) }
    end
    target
  end
end
