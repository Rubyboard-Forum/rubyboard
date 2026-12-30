require "test_helper"

class MemberNotesTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("member-notes-")).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("history")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @owner = create_member(name: "Host", role: "owner")
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  PAD = "My idea\r\n[b]café[/b] <em>draft</em> "
  STAFF = "Staff review about the old account"
  PASSWORD = "correct horse battery staple"

  test "a move preserves the audiences before and after an email-less claim" do
    source = package
    raw = source.join("records.jsonl").read
    [PAD.lines.first.strip, STAFF].each { |text| refute_includes raw, text }
    trial = BoardMove::Import.new(source, source: "library")
    assert_no_difference "MemberNote.count" do
      trial.run
    end
    BoardMove::Import.new(source, source: "library").run(apply: trial.approval)
    assert_equal 2, MemberNote.count
    assert_equal 2, MoveReceipt.sole.retained("history")
    assert_empty ImportedHistory.all
    member = Member.find_by!(name: "Marta")
    pad = MemberNote.pad_for(member).sole
    assert_equal PAD, pad.body
    refute_includes pad.body_before_type_cast, "My idea"
    assert_equal @expected, notes("first").map { |note| note.merge("member" => 31) }
    assert_equal [member.id], notes("second").pluck("member").uniq

    get edit_notepad_path
    assert_redirected_to new_session_path
    code = ArchiveIdentity.find_by!(member: member).issue!(@owner, PASSWORD)
    marta = ArchiveIdentity.claim!(code, PASSWORD, PASSWORD)
    post session_path, params: { email: marta.name, password: PASSWORD }
    get edit_notepad_path
    assert_response :ok
    assert_includes response.headers["Cache-Control"], "no-store"
    refute_includes response.body, STAFF
    assert_select "textarea em", count: 0
    assert_includes response.body, "&lt;em&gt;draft"
    save(PAD.gsub("\r\n", "\n"), pad.revision)
    assert_equal PAD, pad.reload.body
    assert_equal PAD, download.fetch("notepad.txt")
    patch notepad_path, params: { body: "Revised ☀", revision: pad.revision, kind: "member_staff_note" }
    assert_redirected_to edit_notepad_path
    assert_equal "Revised ☀", pad.reload.body
    assert_equal ["Revised ☀", STAFF], notes("third").map { |row| row.dig("data", "text") }
    AccountClosure.reapply!(marta, confirmation: marta.name)
    assert_empty MemberNote.all
    assert_empty notes("closed")
  end

  test "other members cannot read or change the pad by supplying a member number" do
    alice = create_member(name: "Alice")
    pad = MemberNote.blank_pad(alice)
    pad.update!(body: PAD)
    sign_in(@owner)
    get edit_notepad_path, params: { member_id: alice.id }
    assert_response :ok
    refute_includes response.body, "My idea"
    patch notepad_path, params: { body: "Another member", member_id: alice.id, revision: pad.revision }
    assert_response :conflict
    assert_equal PAD, pad.reload.body
    refute download.key?("notepad.txt")
    assert_empty MemberNote.pad_for(@owner)
  end

  test "fresh notes support concurrent tabs, clear and recreate without stale replacement" do
    reader = create_member
    sign_in(reader)
    save("First", "new")
    first = MemberNote.pad_for(reader).sole
    original = first.revision
    save("Second", original)
    patch notepad_path, params: { body: "Concurrent", revision: original }
    assert_response :conflict
    assert_select "#current_note", text: "Second"
    assert_select "#body", text: "Concurrent"
    assert_equal "Second", first.reload.body
    patch notepad_path, params: { body: "☀" * 22_000, revision: first.revision }
    assert_response :unprocessable_content
    save("", first.revision)
    assert_empty MemberNote.pad_for(reader)
    save("New pad", "new")
    patch notepad_path, params: { body: "Old client", revision: original }
    assert_response :conflict
    assert_equal "New pad", MemberNote.pad_for(reader).sole.body
    Category.create!(name: "Club").forums.create!(name: "Letters")
    ENV.delete("HISTORY_KEY_FILE")
    assert_empty notes("unsealed")
    data = @root.join("unsealed", "records.jsonl").read
    refute_includes data, "New pad"
    assert_includes data, "member_notepad records omitted"
  end

  test "ambiguous owners and invalid audiences abort the entire transfer" do
    source = package(owner: 999)
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(source, source: "library").run }
    assert_empty MemberNote.all
    assert_nil Member.find_by(name: "Marta")
    valid = @expected.first
    [valid.except("member"), valid.merge("table" => "member_staff_note"),
     valid.merge("data" => { "text" => "x" * 65_536 }), valid.merge("actor" => 31),
     valid.merge("data" => { "text" => "a\0b" })].each do |row|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row) }
    end
  end

  private

  def save(text, revision)
    patch notepad_path, params: { body: text, revision: revision }
    assert_redirected_to edit_notepad_path
  end

  def download
    post personal_export_path, params: { current_password: PASSWORD }
    assert_response :success
    entries = nil
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      entries = zip.to_h { |entry| [entry.name, entry.get_input_stream.read.dup.force_encoding("UTF-8")] }
    end
    refute_includes entries.values.join, STAFF
    entries
  end

  def package(owner: 31)
    source = @root.join("source").tap { |directory| directory.mkdir(0o700) }
    origin = SecureRandom.hex(16)
    @expected = BoardMove::MemberNotes::KINDS.zip([PAD, STAFF]).map do |kind, body|
      BoardMove::MemberNotes.build(engine: "mybb18", origin: origin, original_id: 31, member: owner, kind: kind, body: body)
    end
    BoardMove::Package.new(source).write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "mybb18")
        writer.add("forum", id: 33, name: "Gallery")
        writer.add("topic", id: 45, title: "A topic", pinned: false, locked: false)
        writer.add("post", id: 46, author: 31, name: "Marta", time: 1_600_000_100, body: "A photo")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 33, section: 1, parent: 0, position: 1, description: "", access: "review")
      out.add("member", id: 31, name: "Marta", time: 1_600_000_000, signature: "", status: "active")
      @expected.each { |note| out.add_history(note, preserved: true) }
    end
    source
  end

  def notes(directory)
    dest = @root.join(directory).tap { |path| path.mkdir(0o700) }
    BoardMove::Export.run(dest)
    rows = []
    BoardMove::Package.new(dest).each do |row|
      rows << row["record"] if row["type"] == "history" && BoardMove::MemberNotes::KINDS.include?(row["record"]["kind"])
    end
    rows.sort_by { |row| row["kind"] }
  end
end
