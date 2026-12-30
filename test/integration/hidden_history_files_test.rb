require "test_helper"

class HiddenHistoryFilesTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"
  PRIVATE_TEXT = /never published|private-photo|SEVMRCBCWVRF/

  setup do
    @scratch = Pathname.new(Dir.mktmpdir).realpath
    @saved = ENV.to_h.slice("HISTORY_KEY_FILE", "RUBYBOARD_MEDIA_MIB")
    key = @scratch.join("history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    ENV.delete("RUBYBOARD_MEDIA_MIB")
    @origin = SecureRandom.hex(16)
    @owner = create_member(name: "Host", role: "owner")
  end

  teardown do
    %w[HISTORY_KEY_FILE RUBYBOARD_MEDIA_MIB].each { |name| ENV[name] = @saved[name] }
    FileUtils.remove_entry_secure(@scratch.to_s)
  end

  test "an approved import charges headers once and rolls back a whole over-budget transfer" do
    bytes = Random.new(22).bytes(600.kilobytes)
    rows = history("pending", 13, bytes) + history("removed", 14, bytes)
    path = package(rows)
    trial = importer(path)
    trial.run
    assert_empty ImportedHistory.all
    ENV["RUBYBOARD_MEDIA_MIB"] = "1"
    assert_no_difference %w[Member.count Forum.count ImportedHistory.count ImportReference.count MoveReceipt.count] do
      assert_raises(BoardImage::Invalid) { importer(path).run(apply: trial.approval) }
    end
    assert_equal 0, MediaBudget.used
    ENV["RUBYBOARD_MEDIA_MIB"] = "2"
    importer(path).run(apply: trial.approval)
    assert_equal [bytes.bytesize] * 2, ImportedHistory.where.not(byte_size: nil).pluck(:byte_size)
    assert_equal bytes.bytesize * 2, BoardUsage.new.attachments
    assert_equal BoardUsage.new.media, MediaBudget.used
    assert_raises(BoardImage::Invalid) { MediaBudget.check!(1.megabyte) }
    assert_equal rows.size, ImportedHistory.count
    assert_empty PostAttachment.all
    assert_empty PostImage.all
    assert_empty PostReview.all

    ENV.delete("HISTORY_KEY_FILE")
    assert_empty exported("no-key")
    refute_match PRIVATE_TEXT, @scratch.join("no-key/records.jsonl").read
  end

  test "payloads stay private and closing one author deletes only their pending text and file parts" do
    bytes = "HELD BYTES\0\xff".b + Random.new(17).bytes(500.kilobytes)
    pending = history("pending", 21, bytes)
    removed = history("removed", 22, bytes)
    peer = history("pending", 23, bytes, member: 83)
    rows = pending + removed + peer
    path = package(rows)
    trial = importer(path)
    trial.run
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval)
    author = Member.find_by!(name: "Writer")
    members = { 82 => author.id, 83 => Member.find_by!(name: "Peer").id }
    assert_equal rows.size, ImportedHistory.count
    ImportedHistory.find_each { |entry| refute_match PRIVATE_TEXT, entry.payload_before_type_cast }
    expected = rows.map { |row| row.merge("member" => members.fetch(row.fetch("member"))) }
    assert_equal expected, exported("returned")
    assert_empty ImportedHistory.where.not(post_id: nil)

    sign_in @owner
    [admin_imported_histories_path("club"), admin_usage_path].each do |endpoint|
      get endpoint
      assert_response :success
      refute_match PRIVATE_TEXT, response.body
    end
    get admin_imported_histories_path("club", kind: "hidden_file_head")
    assert_response :success
    assert_select "article", count: 3
    assert_select "article strong", /Archived file/
    refute_match(/hidden_part|hidden_file_part|Hidden file part|Hidden file head/, response.body)
    assert_select "a", text: "All (6)"
    get admin_imported_histories_path("club", kind: "hidden_file_part")
    assert_response :not_found
    delete session_path
    invitation = ArchiveIdentity.find_by!(member: author).issue!(@owner, PASSWORD)
    author = ArchiveIdentity.claim!(invitation, PASSWORD, PASSWORD)
    post session_path, params: { email: author.name, password: PASSWORD }
    post personal_export_path, params: { current_password: PASSWORD, previous_text: "1" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      zip.each do |entry|
        refute_match PRIVATE_TEXT, entry.name
        contents = zip.read(entry).b
        refute_match PRIVATE_TEXT, contents
        refute_includes contents, bytes
      end
    end
    assert_difference "ImportedHistory.count", -pending.size do
      AccountClosure.reapply!(author, confirmation: author.name)
    end
    assert_equal bytes.bytesize * 2, MediaBudget.used
    assert_equal expected.drop(pending.size), exported("after-closure")
  end

  test "one retention cutoff covers an entire file on import, export and purge" do
    deadline = 1.hour.from_now.change(usec: 0)
    bytes = Random.new(19).bytes(500.kilobytes)
    rows = history("removed", 31, bytes, expires: deadline.to_i)
    importer = BoardMove::HistoryImport.new("club")
    issues = []
    rows.each { |row| importer.review(row) }
    rows.first(2).each { |row| importer.add(row, issues: issues) }
    travel_to deadline do
      rows.drop(2).each { |row| importer.add(row, issues: issues) }
      assert_empty issues
      assert_equal rows.size, ImportedHistory.count
      assert_empty ImportedHistory.available
      assert_equal bytes.bytesize, MediaBudget.used
    end

    # Start an export before expiry, then cross the deadline before the
    # history phase. The entire group shares the package's original cutoff.
    forum = Category.create!(name: "Club").forums.create!(name: "Talk", access_mode: "public")
    path = directory("crossing")
    BoardMove::Package.new(path).write("rubyboard") do |out|
      BoardTransfer::Export.run(out.discussions, ids: [forum.id])
      travel_to deadline do
        BoardMove::HistoryExport.new(out).write
      end
    end
    assert_equal rows.map { |row| row.except("member") }, read_history(path)
    travel_to deadline do
      assert_empty exported("expired")
      assert_equal rows.size, ImportedHistory.purge_expired!
      assert_equal 0, MediaBudget.used
      assert_equal 0, ImportedHistory.purge_expired!
    end
  end

  test "a rehearsed import cannot silently change to an expired file or keep any orphan parts" do
    deadline = 1.hour.from_now
    rows = history("pending", 33, "HELD BYTES", expires: deadline.to_i)
    path = package(rows)
    trial = importer(path)
    trial.run
    travel_to deadline do
      assert_no_difference %w[Member.count ImportedHistory.count ImportReference.count] do
        assert_raises(BoardMove::Invalid) { importer(path).run(apply: trial.approval) }
        assert_raises(BoardMove::Invalid) { BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval) }
      end
      expired = importer(path)
      expired.run
      assert_not_equal trial.approval, expired.approval
      importer(path).run(apply: expired.approval)
      assert_empty ImportedHistory.all
      assert_equal 0, MediaBudget.used
    end
  end

  private

  def history(kind, id, bytes, member: 82, expires: nil)
    parent = BoardMove::HistoryRecord.build({
      "kind" => kind, "table" => "posts", "id" => id, "time" => 1_600_000_000, "member" => member,
      "expires" => expires, "post" => id, "data" => { "post_id" => id, "poster_id" => member,
        "topic_id" => 1, "forum_id" => 1, "post_time" => 1_600_000_000, "post_text" => "never published" }
    }.compact, engine: "phpbb33", origin: @origin).except("post")
    rows = [parent]
    BoardMove::HiddenFile.each_record(parent: parent, id: id + 100, name: "private-photo.jpg", bytes: bytes) do |row|
      rows << row
    end
    rows
  end

  def package(rows)
    path = directory("incoming")
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "phpbb33")
        writer.add("forum", id: 1, name: "Talk")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      { 82 => "Writer", 83 => "Peer" }.each do |id, name|
        out.add("member", id: id, name: name, time: 1_500_000_000, signature: "", status: "active")
      end
      rows.each { |row| out.add_history(row, preserved: true) }
    end
    path
  end

  def directory(name) = @scratch.join(name).tap { |dir| dir.mkdir(0o700) }
  def importer(path) = BoardMove::Import.new(path, source: "club")

  def exported(name)
    path = directory(name)
    BoardMove::Export.run(path)
    read_history(path)
  end

  def read_history(path)
    rows = []
    BoardMove::Package.new(path).each { |section| rows << section.fetch("record") if section["type"] == "history" }
    rows
  end
end
