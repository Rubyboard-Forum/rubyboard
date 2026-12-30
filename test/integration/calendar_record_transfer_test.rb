require "test_helper"

class CalendarRecordTransferTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @annual = row("smf20", "holiday", 1, "event_date" => "0004-02-29", "title" => "Original holiday")
    @leap = row("smf21", "holiday", 1, "event_date" => "1004-02-29", "title" => "")
    @linked = row("smf21", "event", 1, "start_date" => "2026-03-29", "end_date" => "2026-03-30",
      "id_board" => 8, "id_topic" => 5, "title" => "Private gathering", "id_member" => 17,
      "start_time" => nil, "end_time" => nil, "timezone" => nil, "location" => "Hidden venue")
    @personal = row("mybb18", "event", 1, "cid" => 8, "uid" => 17, "name" => "Private gathering",
      "description" => "<em>Staff wording</em>\r\n[quote]Cámara 🌅[/quote]", "visible" => 0,
      "private" => 1, "dateline" => 1_700_000_000, "starttime" => 1_800_000_000, "endtime" => 0,
      "timezone" => "+5.75", "ignoretimezone" => 0, "usingtime" => 1, "repeats" => "Unparsed: {invalid}")
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "staged import archives literal dates and encrypted event evidence without assigning access" do
    rows = [@annual, @leap, @linked, @personal]
    path = write_source(rows, captured: true)
    report = BoardMove::Inventory.report(path)
    assert_equal({ "holiday" => 2, "event" => 2, "policy" => 0, "setting" => 0, "calendar" => 0,
      "catalogs" => 3 }, report[:calendar_records])
    assert_equal({ "calendar" => 1, "calendar_holidays" => 1 }, report.dig(:table_review, :partial_mapping))
    trial = BoardMove::Import.new(path, source: "photos")
    assert_no_difference %w[Forum.count ImportedCalendarRecord.count MoveReceipt.count] do
      trial.run
    end
    assert_no_difference %w[AlertMail.count ForumGrant.count Membership.count] do
      BoardMove::StagedImport.new(path, source: "photos").resume!(apply: trial.approval, batch_size: 1)
    end
    receipt = MoveReceipt.sole
    assert_equal rows.size, receipt.retained("calendar_record")
    assert_equal({ "holiday" => 2, "event" => 2 }, receipt.outcomes.dig("calendar_record", "kinds"))
    assert_equal report[:table_review], receipt.review
    assert_equal rows, ImportedCalendarRecord.order(:id).map(&:transfer_row)
    ImportedCalendarRecord.find_each do |record|
      assert_predicate record, :readonly?
      assert record.encrypted_attribute?(:fields)
      private_text_absent(record.fields_before_type_cast)
    end
    assert_equal 1, Topic.count
    assert_equal ["Evening"], Post.pluck(:body)
    private_text_absent(receipt.as_json.to_json)
    private_text_absent(report.to_json)
    result = export
    assert_equal rows, read_calendar(result)
    assert_equal rows.size, BoardMove::Inventory.report(result).dig(:table_review, :partial_mapping, "imported_calendar_records")
    assert_equal({ matched: 4, missing: 0, added: 0 }, compare(path, result))
  end

  test "archived calendars alone never claim live source table capture" do
    source = write_source([@annual, @leap, @linked])
    report = BoardMove::Inventory.report(source)
    assert_equal({ "calendar" => 1, "calendar_holidays" => 1 }, report.dig(:table_review, :no_mapping))
    import(source, "albums")
    assert_equal report[:table_review], MoveReceipt.sole.review
  end

  test "calendar configuration and duplicate policy evidence are immutable data, never grants" do
    fields = { "cid" => 8, "gid" => 2, "canviewcalendar" => 1, "canaddevents" => 1,
      "canbypasseventmod" => 1, "canmoderateevents" => 1 }
    calendar = { "name" => "Private gathering", "disporder" => 1, "startofweek" => 1,
      "showbirthdays" => 1, "eventlimit" => 5, "moderation" => 0, "allowhtml" => 1,
      "allowmycode" => 1, "allowimgcode" => 1, "allowvideocode" => 1, "allowsmilies" => 1 }
    rows = [row("mybb18", "calendar", 8, calendar), row("mybb18", "policy", 1, fields),
      row("mybb18", "policy", 2, fields), row("mybb18", "policy", 3, fields.merge("canviewcalendar" => 0)),
      row("mybb18", "policy", 2**63 - 1, fields.except("cid")),
      row("smf21", "policy", 1, "id_group" => -1, "permission" => "calendar_view", "add_deny" => 0),
      row("smf21", "setting", 1, "variable" => "cal_enabled", "value" => "0"),
      row("mybb18", "setting", 1, "name" => "enablecalendar", "value" => "1")]
    source = write_source(rows)
    assert_no_difference %w[Group.count Membership.count ForumGrant.count AlertMail.count] do
      import(source, "club")
    end
    assert_equal 5, MoveReceipt.sole.outcomes.dig("calendar_record", "kinds", "policy")
    assert_equal rows, read_calendar(export)
    private_text_absent(MoveReceipt.sole.as_json.to_json)
  end

  test "only explicitly captured calendar tables count in the source inventory" do
    tables = %w[calendar calendar_holidays calendars calendarpermissions events settings usergroups permissions]
    db = Struct.new(:table_names) do
      def query(*) = Struct.new(:rows).new([[1]])
    end.new(tables)
    package_class = Struct.new(:engine, :captured) do
      def add(_type, **record)
        captured << record[:table] if record[:calendar_captured]
      end
    end
    old = ENV["PRESERVE_CALENDAR"]
    %w[yes no].each do |choice|
      ENV["PRESERVE_CALENDAR"] = choice
      { "smf20" => tables.first(2), "smf21" => tables.first(2), "mybb18" => tables[2..4], "phpbb33" => [] }.each do |engine, expected|
        collector = package_class.new(engine, [])
        BoardMove::Inventory.native(collector, db)
        assert_equal choice == "yes" ? expected : [], collector.captured
      end
    end
  ensure
    ENV["PRESERVE_CALENDAR"] = old
  end

  test "identical catalogs can occur under two import names and distinct snapshots keep their own IDs" do
    rows = (1..27).map { |id| @annual.merge("id" => id) }
    other = @annual.merge("catalog" => "4" * 32)
    import(write_source(rows + [other]), "a")
    import(write_source(rows.reverse), "b")
    assert_equal 55, ImportedCalendarRecord.count
    assert_equal rows + [other], read_calendar(export)
    edited = @annual.merge("fields" => @annual["fields"].merge("title" => "Different"))
    [rows.drop(1), [edited] + rows.drop(1)].each do |bad|
      assert_no_difference %w[ImportedCalendarRecord.count Forum.count MoveReceipt.count] do
        error = assert_raises(BoardMove::Invalid) { import(write_source(bad), "conflict") }
        assert_match(/Conflicting calendar catalogs/, error.message)
      end
    end
  end

  test "comparison binds calendar, local references and exact values independent of field order" do
    original = write_source([@linked, @personal])
    reordered = @linked.merge("fields" => @linked["fields"].to_a.reverse.to_h)
    assert_equal 2, compare(original, write_source([@personal, reordered]))[:matched]
    changes = [@linked.merge("id" => 2), @linked.merge("catalog" => "e" * 32)]
    { "title" => "Renamed", "id_member" => 0, "id_topic" => 65, "timezone" => "",
      "start_time" => "00:00:00", "location" => "Outside" }.each do |key, value|
      changes << @linked.merge("fields" => @linked["fields"].merge(key => value))
    end
    changes.each do |after|
      assert_equal({ matched: 1, missing: 1, added: 1 }, compare(original, write_source([after, @personal])))
    end
  end

  test "mixed engines under a single catalog, malformed records and repeated keys fail closed" do
    invalid = [@personal, @annual.merge("catalog" => @personal["catalog"]), @personal.merge("id" => 0),
      @personal.merge("catalog" => "invalid"), @personal.merge("fields" => @personal["fields"].except("private")),
      @personal.merge("fields" => @personal["fields"].merge("extra" => "Sensitive"))]
    invalid.each do |bad|
      source = write_source([@personal, bad])
      error = assert_raises(BoardMove::Invalid) { BoardMove::Inventory.report(source) }
      private_text_absent(error.message)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(source, source: "bad").run }
    end
    assert_empty ImportedCalendarRecord.all
    assert_empty Forum.all
  end

  private

  def row(engine, kind, id, fields)
    catalog = { "smf20" => "a", "smf21" => "b", "mybb18" => "c" }.fetch(engine) * 32
    { "type" => "calendar_record", "engine" => engine, "kind" => kind, "catalog" => catalog,
      "id" => id, "fields" => fields }
  end

  def private_text_absent(value)
    refute_match(/Private gathering|Hidden venue|Original holiday|Staff wording|Unparsed/, value)
  end

  def compare(before, after)
    result = BoardMove::ContentComparison.compare(before, after)
    private_text_absent(result.to_json)
    result.fetch(:comparisons).fetch("calendar_record")
  end

  def import(path, source)
    trial = BoardMove::Import.new(path, source: source)
    trial.run
    BoardMove::Import.new(path, source: source).run(apply: trial.approval)
  end

  def folder = @root.join(SecureRandom.hex(8)).tap { |directory| directory.mkdir(0o700) }

  def read_calendar(path)
    records = []
    BoardMove::Package.new(path).each { |row| records << row if row["type"] == "calendar_record" }
    records
  end

  def export
    folder.tap { |path| BoardMove::Export.run(path) }
  end

  def write_source(rows, captured: false)
    target = folder
    stamp = Time.utc(2025, 6, 8).to_i
    BoardMove::Package.new(target).write("smf21") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "smf21")
        records.add("forum", id: 8, name: "Club")
        records.add("topic", id: 5, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 3, author: 17, name: "Marta", time: stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 4, name: "Club", position: 1)
      out.add("branch", id: 8, section: 4, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: "active")
      %w[calendar calendar_holidays].each do |table|
        marker = captured ? { calendar_captured: true } : {}
        out.add("table", table: table, rows: 1, **marker)
      end
      rows.each { |record| out.add("calendar_record", **record.except("type")) }
    end
    target
  end
end
