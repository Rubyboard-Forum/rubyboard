require "test_helper"

class ReasonRecordTransferTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("board.history")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a rehearse and staged import retains complete reason catalogs without publishing choices" do
    originals = [mybb, *phpbb_long.reverse]
    path = write_source(originals)
    report = BoardMove::Inventory.report(path)
    assert_equal({ "reason" => 2, "description" => 2, "catalogs" => 2 }, report[:reason_records])
    assert_equal({ "reportreasons" => 1 }, report.dig(:table_review, :partial_mapping))
    refute_includes report.to_json, "report_reason_wrong"
    refute_includes report.to_json, "First page"
    trial = BoardMove::Import.new(path, source: "club")
    assert_no_difference %w[ImportedReasonRecord.count ReportReason.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_equal 0, ReportReason.count
    receipt = MoveReceipt.sole
    assert_equal report[:table_review], receipt.review
    assert_equal 4, receipt.retained("reason_record")
    assert_equal({ "reason" => 2, "description" => 2 }, receipt.outcomes.dig("reason_record", "kinds"))
    refute_includes receipt.to_json, "First page"
    assert_equal 2, ImportedReasonRecord.definitions.count
    assert_equal originals, ImportedReasonRecord.order(:id).map(&:transfer_row)
    ImportedReasonRecord.all.each do |record|
      assert_predicate record, :readonly?
      assert record.encrypted_attribute?(:fields)
      refute_includes record.fields_before_type_cast, "report_reason_wrong"
      refute_includes record.fields_before_type_cast, "First page"
    end
    destination = export
    assert_equal originals, read_reasons(destination)
    assert_equal({ matched: 4, missing: 0, added: 0 },
      BoardMove::ContentComparison.compare(path, destination).dig(:comparisons, "reason_record"))
    assert_equal 4, BoardMove::Inventory.report(destination).dig(:table_review, :partial_mapping, "imported_reason_records")
  end

  test "an older archive by itself does not imply the current table was captured" do
    source = write_source([mybb], captured: false)
    report = BoardMove::Inventory.report(source)
    assert_equal({ "reportreasons" => 1 }, report.dig(:table_review, :no_mapping))
    assert_equal 1, report.dig(:reason_records, "reason")
  end

  test "scope and language tokens are literal and suggestions require approval" do
    original = ImportedReasonRecord.import!(mybb, source: "club")
    assert_equal "Wrong Forum", original.suggested_label
    assert original.post_option?
    assert_equal 4, original.position
    refute original.requires_details?
    ["post", "post,profile", "reputation,post", "all"].each do |scope|
      assert ImportedReasonRecord.import!(mybb(scope), source: SecureRandom.hex(5)).post_option?
    end
    ["", "post,plugin", "post, profile", "profile,reputation", "all,post", "Post", "post,"].each do |scope|
      refute ImportedReasonRecord.import!(mybb(scope), source: SecureRandom.hex(5)).post_option?
    end
    ["<lang:unknown>", "<b>Title</b>", "one\ntwo", "a" * 101].each do |label|
      refute ImportedReasonRecord.import!(mybb("post", label), source: SecureRandom.hex(5)).suggested_label
    end
    assert_equal 0, ReportReason.count
  end

  test "only an owner can read a complete description and the output uses part order" do
    phpbb_long.reverse.each { |row| ImportedReasonRecord.import!(row, source: "books") }
    record = ImportedReasonRecord.definitions.sole
    assert record.long_description?
    assert record.original_description.start_with?("First page")
    assert record.original_description.length <= 801
    path = admin_reason_text_path(record)
    get path
    assert_redirected_to new_session_path
    sign_in(create_member(name: "Reader"))
    get path
    assert_response :forbidden
    reset!
    sign_in(create_member(name: "Host", role: "owner"))
    get path
    assert_response :success
    assert_equal "text/plain", response.media_type
    assert_includes response.headers["Content-Disposition"], "attachment"
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_equal long_text.b, response.body.b
    get admin_reason_text_path(ImportedReasonRecord.where(kind: "description").first)
    assert_response :not_found
    get admin_reason_text_path(ImportedReasonRecord.import!(mybb, source: "club"))
    assert_response :not_found
  end

  test "a malformed source stops before import" do
    header, first, last = phpbb_long
    [[header], [first, last], [first, first, header], [mybb, mybb],
      [mybb, header.merge("catalog" => mybb["catalog"]), first, last],
      [mybb.merge("fields" => mybb["fields"].merge("extra" => 128))]].each do |invalid|
      assert_raises(BoardMove::Invalid) { BoardMove::Inventory.report(write_source(invalid)) }
    end
    assert_equal 0, ImportedReasonRecord.count
  end

  test "RubyBoard choices and the historical label at report time return independently" do
    author = create_member(name: "Martin")
    actor = create_member(name: "Lena")
    forum = Category.create!(name: "Club").forums.create!(name: "Workshop")
    post = forum.start_topic(author, "Parts", "Two wheels").posts.first
    selected = ReportReason.create!(label: "Duplicate listing", position: 7, enabled: true, require_details: true)
    ReportReason.create!(label: "Old label", position: 100)
    Report.submit!(actor, post.id, category: selected.selector, details: "See my earlier thread", revision: post.revision_number)
    selected.update!(label: "Duplicate advert", require_details: false)
    path = export
    entries = read_reasons(path)
    assert_equal 2, entries.length
    assert_equal ["rubyboard"], entries.pluck("engine").uniq
    assert_equal ["Duplicate advert", "Old label"], entries.map { |row| row.dig("fields", "label") }
    assert_equal [1, 0], entries.map { |row| row.dig("fields", "enabled") }
    reports = []
    BoardMove::Package.new(path).each do |row|
      reports << row.dig("record", "data") if row["type"] == "history" && row.dig("record", "kind") == "report"
    end
    assert_equal "Duplicate listing", reports.sole.fetch("reason_label")
    assert_equal true, reports.sole.fetch("reason_requires_details")
    refute_includes path.join("records.jsonl").read, "Duplicate listing"
    entries.each { |row| ImportedReasonRecord.import!(row, source: "return") }
    assert_equal entries, read_reasons(export)
    selected.update!(enabled: false)
    assert_equal 2, read_reasons(export).pluck("catalog").uniq.size
  end

  private

  def mybb(scope = "post", label = "<lang:report_reason_wrong>")
    { "type" => "reason_record", "kind" => "reason", "engine" => "mybb18", "catalog" => "b" * 32,
      "id" => 0, "fields" => { "title" => label, "appliesto" => scope, "extra" => 0, "disporder" => 4 } }
  end

  def long_text = "First page".ljust(131_072, ".") + "later text ☕"

  def phpbb_long
    identity = { "type" => "reason_record", "engine" => "phpbb33", "catalog" => "d" * 32 }
    header = identity.merge("kind" => "reason", "id" => 20, "fields" => {
      "reason_title" => "OFF_TOPIC", "reason_description" => "", "reason_order" => 12,
      "description_bytes" => long_text.bytesize, "description_parts" => 2 })
    parts = [long_text[0...131_072], long_text[131_072..]].map.with_index(1) do |text, part|
      identity.merge("kind" => "description", "id" => 20 * 256 + part,
        "fields" => { "reason_id" => 20, "part" => part, "text" => text })
    end
    [header] + parts
  end

  def folder = @root.join(SecureRandom.hex(8)).tap { |directory| directory.mkdir(0o700) }

  def read_reasons(path)
    records = []
    BoardMove::Package.new(path).each { |row| records << row if row["type"] == "reason_record" }
    records
  end

  def export
    folder.tap { |path| BoardMove::Export.run(path) }
  end

  def write_source(rows, captured: true)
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
      out.add("table", table: "reportreasons", rows: 1, reason_captured: captured)
      rows.each { |record| out.add("reason_record", **record.except("type")) }
    end
    target
  end
end
