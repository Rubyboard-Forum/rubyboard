require "test_helper"
require_relative "../ops/notice_fixture"

class NoticeRecordTransferTest < ActionDispatch::IntegrationTest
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

  test "a staged move retains literal text and disabled notices, with a count-only receipt" do
    path = write_source(NoticeFixture.rows)
    report = BoardMove::Inventory.report(path)
    assert_equal({ "notice" => 3, "part" => 2 }, report[:notice_records])
    assert_equal({ "config_text" => 6 }, report.dig(:table_review, :partial_mapping))
    refute_includes report.to_json, "Contact club staff"
    trial = BoardMove::Import.new(path, source: "club")
    assert_no_difference %w[ImportedNoticeRecord.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    receipt = MoveReceipt.sole
    assert_equal report[:table_review], receipt.review
    assert_equal 5, receipt.retained("notice_record")
    assert_equal({ "notice" => 3, "part" => 2 }, receipt.outcomes.dig("notice_record", "kinds"))
    refute_includes receipt.to_json, "Contact club staff"
    ImportedNoticeRecord.all.each do |record|
      assert_predicate record, :readonly?
      assert record.encrypted_attribute?(:fields)
      refute_includes record.fields_before_type_cast, "Opening hours"
      refute_includes record.fields_before_type_cast, "Contact club staff"
    end
    destination = folder
    BoardMove::Export.run(destination)
    saved = []
    BoardMove::Package.new(destination).each { |row| saved << row if row["type"] == "notice_record" }
    assert_equal 5, NoticeFixture.check!(saved)
    assert_equal({ matched: 5, missing: 0, added: 0 },
      BoardMove::ContentComparison.compare(path, destination).dig(:comparisons, "notice_record"))
    assert_equal 5, BoardMove::Inventory.report(destination).dig(:table_review, :partial_mapping, "imported_notice_records")
  end

  test "older copies do not count as a capture of the current configuration" do
    source = write_source(NoticeFixture.rows, captured: false)
    report = BoardMove::Inventory.report(source)
    assert_equal({ "config_text" => 6 }, report.dig(:table_review, :no_mapping))
  end

  test "partial, duplicate or mismatched catalogs cannot reach a receipt" do
    rows = NoticeFixture.rows
    variants = [rows[0...-1], rows + [rows.first], rows.values_at(0, 1, 2, 4)]
    variants.each do |set|
      assert_raises(BoardMove::Invalid) { BoardMove::Inventory.report(write_source(set)) }
    end
    assert_equal 0, ImportedNoticeRecord.count
    assert_equal 0, MoveReceipt.count
  end

  test "only an owner may inspect an escaped preview or download the complete original" do
    forum = Category.create!(name: "Club").forums.create!(name: "Help")
    ImportReference.create!(source: "club", kind: "forum", original_id: 1, local_id: forum.id)
    rows = NoticeFixture.rows
    rows.first["fields"]["text"] = "<img src='https://example.test/'>Keep private"
    rows.each { |row| ImportedNoticeRecord.import!(row, source: "club") }
    list = admin_imported_notices_path("club")
    file = admin_download_imported_notice_path("club", rows.last["catalog"])
    [list, file].each do |url|
      get url
      assert_redirected_to new_session_path
    end
    sign_in create_member(name: "Reader")
    [list, file].each do |url|
      get url
      assert_response :forbidden
      refute_includes response.body, "Keep private"
      refute_includes response.body, "Contact club staff"
    end
    reset!
    sign_in create_member(name: "Owner", role: "owner", locale: "es-ES")
    get admin_import_audit_path("club")
    assert_select "a[href=?]", list, text: "Avisos de la página de contacto"
    get list
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".acp-menu a[aria-current=page][href=?]", admin_transfer_path
    assert_select "pre", count: 3
    assert_select "pre img", count: 0
    assert_select "pre", text: rows.first["fields"]["text"]
    assert_select "h3", text: /Formulario desactivado/
    assert_select "h3", text: /Estado del formulario desconocido/
    assert_select "a[href=?]", file
    assert_select ".translation_missing", count: 0
    refute_includes response.body, "pine</r>"
    get file
    assert_response :success
    assert_equal "text/plain", response.media_type
    assert_includes response.headers["Content-Disposition"], "attachment"
    assert_includes response.headers["Cache-Control"], "no-store"
    expected = rows.values_at(3, 2).map { |part| part.dig("fields", "text") }.join
    assert_equal expected.b, response.body.b
    get admin_download_imported_notice_path("other", rows.last["catalog"])
    assert_response :not_found
    get admin_imported_notices_path("other")
    assert_response :not_found
  end

  private

  def folder = @root.join(SecureRandom.hex(8)).tap { |directory| directory.mkdir(0o700) }

  def write_source(rows, captured: true)
    target = folder
    stamp = Time.utc(2025, 6, 8).to_i
    BoardMove::Package.new(target).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "phpbb33")
        records.add("forum", id: 8, name: "Club")
        records.add("topic", id: 5, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 3, author: 17, name: "Marta", time: stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 4, name: "Club", position: 1)
      out.add("branch", id: 8, section: 4, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: "active")
      out.add("table", table: "config_text", rows: 6, notice_captured: captured)
      rows.each { |record| out.add("notice_record", **record.except("type")) }
    end
    target
  end
end
