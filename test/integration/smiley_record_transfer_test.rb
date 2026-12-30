require "test_helper"

class SmileyRecordTransferTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @time = Time.utc(2025, 6, 8).to_i
    @marker = "Archive-only ☀"
    @smf20 = [
      record("a", "smf20", "definition", 1, {
        "id_smiley" => 0, "code" => ":arch:", "description" => @marker,
        "smiley_row" => 0, "smiley_order" => 65535, "hidden" => 255, "filename" => "../missing.png"
      }),
      record("a", "smf20", "setting", 1, { "variable" => "smiley_enable", "value" => "0" })
    ]
    @smf21 = [
      record("b", "smf21", "definition", 1, {
        "id_smiley" => 1, "code" => "", "description" => "<em>旧い🌄</em>\r\n\0",
        "smiley_row" => 255, "smiley_order" => 0, "hidden" => 0
      }),
      record("b", "smf21", "definition", 2, {
        "id_smiley" => 3, "code" => ":arch:", "description" => @marker,
        "smiley_row" => 0, "smiley_order" => 8, "hidden" => 1
      }),
      record("b", "smf21", "mapping", 1, { "id_smiley" => -1, "smiley_set" => "Old", "filename" => "../missing.png" }),
      record("b", "smf21", "mapping", 2, { "id_smiley" => 1, "smiley_set" => "Zeta", "filename" => "" }),
      record("b", "smf21", "setting", 1, { "variable" => "smiley_enable", "value" => "1" }),
      record("b", "smf21", "setting", 2, { "variable" => "smiley_sets_names", "value" => "Old\0\x01Té\r\n🌄" })
    ]
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "staged import archives both definitions and incomplete native associations without activating artwork" do
    rows = @smf20 + @smf21.reverse
    path = write_source(rows, engine: "smf21")
    trial = BoardMove::Import.new(path, source: "club")
    assert_no_difference %w[Member.count Forum.count ImportedSmileyRecord.count ForumArtwork.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_equal rows.size, ImportedSmileyRecord.count
    assert_equal rows.size, MoveReceipt.sole.retained("smiley_record")
    assert_equal({ "definition" => 3, "mapping" => 2, "setting" => 3 }, MoveReceipt.sole.outcomes.dig("smiley_record", "kinds"))
    assert_equal Set["smf20", "smf21"], ImportedSmileyRecord.pluck(:engine).to_set
    assert_empty ForumArtwork.all
    assert_empty ForumArtworkLink.all
    refute_includes MoveReceipt.sole.to_json, @marker
    refute_includes MoveReceipt.sole.to_json, "../missing.png"
    ImportedSmileyRecord.find_each do |entry|
      assert_predicate entry, :readonly?
      assert entry.encrypted_attribute?(:fields)
      refute_includes entry.fields_before_type_cast, @marker
      refute_includes entry.fields_before_type_cast, "../missing.png"
    end
    assert_equal sorted(rows), sorted(ImportedSmileyRecord.all.map(&:transfer_row))
    assert_raises(ActiveRecord::ReadOnlyRecord) do
      ImportedSmileyRecord.first.update!(fields: @smf20.first["fields"].merge("description" => "Changed"))
    end

    forum = Forum.find_by!(name: "Club")
    assert_equal "The code :arch: is plain text.", forum.topics.sole.posts.sole.body
    owner = create_member(name: "Host", role: "owner")
    post = forum.topics.sole.posts.sole
    # Public forum read and the author's personal archive cannot activate or
    # expose the archived definition. Its raw path remains private evidence.
    sign_in(owner)
    get topic_path(post.topic)
    assert_response :ok
    assert_not_includes response.body, @marker
    assert_not_includes response.body, "../missing.png"
    stream = PersonalArchive.new(post.member).build
    Zip::File.open_buffer(stream.read) do |zip|
      refute_includes zip.read("data.jsonl"), @marker
      refute_includes zip.read("data.jsonl"), "../missing.png"
    end
    stream.close

    destination = export
    assert_equal sorted(rows), sorted(read_catalogs(destination))
    import(destination, "return")
    assert_equal rows.size * 2, ImportedSmileyRecord.count
    assert_equal rows.size, MoveReceipt.find_by!(source: "return").retained("smiley_record")
    assert_equal sorted(rows), sorted(read_catalogs(export))
  end

  test "only an owner may inspect or download a full catalog, scoped to one source" do
    import(write_source(@smf20 + @smf21), "club")
    list = admin_imported_smileys_path("club")
    archive = @smf21.first.fetch("catalog")
    file = admin_download_imported_smileys_path("club", archive)
    [list, file].each do |url|
      get url
      assert_redirected_to new_session_path
    end
    sign_in create_member(name: "Reader")
    [list, file].each do |url|
      get url
      assert_response :forbidden
      refute_includes response.body, @marker
    end
    reset!
    sign_in create_member(name: "Host", role: "owner", locale: "es-ES")
    get admin_import_audit_path("club")
    assert_select "a[href=?]", list, text: "Lista original de emoticonos de SMF"
    get list, params: { catalog: archive }
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".acp-menu a[aria-current=page][href=?]", admin_transfer_path
    assert_select ".smiley-list .data", count: 6
    assert_select ".smiley-list img, .smiley-list em", count: 0
    assert_includes response.body, "&lt;em&gt;"
    assert_includes response.body, "\\u0000"
    assert_includes response.body, "../missing.png"
    assert_select "a[href=?]", file
    get list, params: { kind: "mapping", catalog: archive }
    assert_select ".smiley-list .data", count: 2
    get list, params: { kind: "unrelated" }
    assert_response :not_found
    get list, params: { catalog: "c" * 32 }
    assert_response :not_found
    get admin_download_imported_smileys_path("other", archive)
    assert_response :not_found
    get file
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_includes response.headers["Content-Disposition"], "rubyboard-smileys-#{archive}.jsonl"
    assert_equal sorted(@smf21), sorted(response.body.lines.map { |line| JSON.parse(line) })
    assert_empty ForumArtwork.all
  end

  test "inventory and comparison track exact inert records without printing their contents" do
    source = write_source(@smf21)
    summary = BoardMove::Inventory.report(source)
    assert_equal({ "definition" => 2, "mapping" => 2, "setting" => 2, "catalogs" => 1 }, summary[:smiley_records])
    same = BoardMove::ContentComparison.compare(source, write_source(@smf21.reverse))
    assert same[:exact_content]
    assert_equal 6, same.dig(:comparisons, "smiley_record", :matched)
    changed = @smf21.deep_dup
    changed.first["fields"]["code"] = ":other:"
    result = BoardMove::ContentComparison.compare(source, write_source(changed))
    refute result[:exact_content]
    assert_equal 1, result.dig(:comparisons, "smiley_record", :missing)
    refute_includes JSON.generate(result), @marker
  end

  test "deduplicates identical source catalogs and refuses conflicting definitions or incomplete duplicates" do
    import(write_source(@smf21), "first")
    reversed_fields = @smf21.reverse.map { |row| row.merge("fields" => row.fetch("fields").to_a.reverse.to_h) }
    import(write_source(reversed_fields), "second")
    assert_equal @smf21.size * 2, ImportedSmileyRecord.count
    assert_equal sorted(@smf21), sorted(read_catalogs(export))

    changed = @smf21.deep_dup
    changed.first["fields"]["code"] = ":different:"
    partial = @smf21[0...-1]
    [changed, partial].each do |rows|
      assert_no_difference %w[ImportedSmileyRecord.count Member.count Forum.count MoveReceipt.count] do
        error = assert_raises(BoardMove::Invalid) { import(write_source(rows), "conflict") }
        assert_match(/Conflicting smiley catalogs/, error.message)
      end
    end
  end

  test "rejects malformed or duplicate native keys and inconsistent sequence before writing any data" do
    invalid = [
      @smf21 + [@smf21.first],
      @smf21[1..],
      @smf21.map { |row| row == @smf21[1] ? row.merge("fields" => row.fetch("fields").merge("id_smiley" => 1)) : row },
      @smf21.map { |row| row == @smf21.last ? row.merge("engine" => "smf20") : row },
      [@smf20.first.merge("fields" => @smf20.first.fetch("fields").merge("invalid" => "bad"))],
      [@smf21[2].merge("engine" => "smf20")]
    ]
    invalid.each do |rows|
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(write_source(rows), source: "bad").run }
      assert_empty ImportedSmileyRecord.all
      assert_empty MoveReceipt.all
      assert_empty Member.all
    end
  end

  test "retains a full-size native setting value with UTF8, control bytes and newlines" do
    raw = ("🌄" * 1000) + ("\0" * 60_000) + "\r\n" + ("x" * 1533)
    assert_equal 65_535, raw.bytesize
    row = record("c", "smf21", "setting", 1, { "variable" => "smiley_sets_known", "value" => raw })
    import(write_source([row]), "club")
    assert_equal row, ImportedSmileyRecord.sole.transfer_row
    assert_equal [row], read_catalogs(export)
  end

  test "an incomplete stored ordinal sequence cannot become a new exported catalog" do
    import(write_source(@smf21), "club")
    ImportedSmileyRecord.where(kind: "definition", origin_id: 1).delete_all
    assert_raises(BoardMove::Invalid) { export }
  end

  private

  def record(catalog, engine, kind, id, fields)
    { "type" => "smiley_record", "catalog" => catalog * 32, "engine" => engine, "kind" => kind, "id" => id, "fields" => fields }
  end

  def sorted(rows)
    rows.sort_by { |row| row.values_at("catalog", "kind", "id") }
  end

  def folder
    @root.join(SecureRandom.hex(8)).tap { |directory| directory.mkdir(0o700) }
  end

  def export
    folder.tap { |path| BoardMove::Export.run(path) }
  end

  def read_catalogs(path)
    rows = []
    BoardMove::Package.new(path).each { |row| rows << row if row["type"] == "smiley_record" }
    rows
  end

  def import(path, source)
    trial = BoardMove::Import.new(path, source: source)
    trial.run
    BoardMove::Import.new(path, source: source).run(apply: trial.approval)
  end

  def write_source(rows, engine: "smf21")
    path = folder
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, engine)
        records.add("forum", id: 8, name: "Club")
        records.add("topic", id: 5, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 3, author: 17, name: "Marta", time: @time, body: "The code :arch: is plain text.")
        records.finish
      end
      out.add("section", id: 4, name: "Club", position: 1)
      out.add("branch", id: 8, section: 4, parent: 0, position: 1, description: "", access: "public")
      out.add("member", id: 17, name: "Marta", time: @time, signature: "", status: "active")
      rows.each { |row| out.add("smiley_record", **row.except("type")) }
    end
    path
  end
end
