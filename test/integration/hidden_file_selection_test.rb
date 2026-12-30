require "test_helper"

class HiddenFileSelectionTest < ActionDispatch::IntegrationTest
  setup do
    @scratch = Pathname.new(Dir.mktmpdir).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    @key = @scratch.join("history.key")
    BoardMove::HistoryCipher.generate(@key)
    ENV["HISTORY_KEY_FILE"] = @key.to_s
    @deadline = 1.hour.from_now
    @parent = parent("a" * 32, "pending", expires: @deadline.to_i)
    @other = parent("b" * 32, "removed")
    @selection = select_file(@parent, 71)
    @bytes = "Confidential binary\0\xff".b + Random.new(14).bytes(BoardMove::HiddenFile::PART_BYTES)
    @parts = attachment(@parent, 71, @bytes)
    @retained = [@parent] + attachment(@parent, 72, "Second file") + [@other] + attachment(@other, 71, "Second board")
    @rows = [@parent] + @parts + @retained.drop(1)
    @path = directory("transfer")
    package(@path, @rows)
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@scratch.to_s)
  end

  test "private review lists metadata once and the operator can extract only the chosen bytes" do
    report = @scratch.join("review.jsonl")
    assert_equal({ "hidden_file_head" => 3, "pending" => 1, "removed" => 1 }, review(report))
    assert_equal 0o600, report.stat.mode & 0o777
    assert_equal @rows.reject { |row| row["kind"] == BoardMove::HiddenFile::PART },
      report.readlines.map { |line| JSON.parse(line) }
    refute_match(/payload|Confidential binary|Second file|Second board/, report.read)
    refute_includes report.read, Base64.strict_encode64(@bytes.byteslice(0, 27))
    assert_raises(Errno::EEXIST) { review(report) }

    { @selection => @bytes, select_file(@parent, 72) => "Second file", select_file(@other, 71) => "Second board" }
      .each_with_index do |(selection, bytes), index|
        output = @scratch.join("copy-#{index}.bin")
        assert_equal({ bytes: bytes.bytesize }, selection.extract(@path, output))
        assert_equal 0o600, output.stat.mode & 0o777
        assert_equal bytes, output.binread
      end
    refute @scratch.join("untrusted.php").exist?
  end

  test "destinations must be new private files outside the transfer" do
    existing = @scratch.join("keep.bin")
    existing.binwrite("untouched")
    symlink = @scratch.join("alias.bin")
    File.symlink(existing, symlink)
    [existing, symlink].each do |destination|
      assert_raises(Errno::EEXIST) { @selection.extract(@path, destination) }
    end
    assert_equal "untouched", existing.binread
    shared = directory("shared")
    shared.chmod(0o755)
    [@path, shared, directory("public")].each do |dir|
      assert_raises(BoardMove::Invalid) { review(dir.join("review.jsonl")) }
      assert_raises(BoardMove::Invalid) { @selection.extract(@path, dir.join("copy.bin")) }
      refute dir.join("review.jsonl").exist?
      refute dir.join("copy.bin").exist?
    end
    assert_raises(BoardMove::Invalid) { @selection.extract(@path, @scratch.join("copy.php")) }
    refute @scratch.join("copy.php").exist?
  end

  test "malformed and missing origin or file IDs cannot select any file" do
    origin = @parent.fetch("origin")
    [nil, "", "71", "all", "#{origin.upcase}:71", "#{origin}:071", "#{origin}:0", "#{origin}:-1",
      "#{origin}:71\n", "#{origin}:#{2**63}"].each do |choice|
      assert_raises(BoardMove::Invalid) { BoardMove::HiddenFileSelection.new(choice) }
    end
    import
    missing = select_file(@other, 72)
    output = @scratch.join("absent.bin")
    assert_raises(BoardMove::Invalid) { missing.extract(@path, output) }
    refute output.exist?
    assert_raises(BoardMove::Invalid) { missing.remove_from_board }
    assert_equal @rows.size, ImportedHistory.count
  end

  test "wrong keys and late package corruption leave neither file nor report behind" do
    other_key = @scratch.join("other.key")
    BoardMove::HistoryCipher.generate(other_key)
    [nil, other_key.to_s].each do |wrong|
      ENV["HISTORY_KEY_FILE"] = wrong
      assert_unverified_transfer_refused
    end
    ENV["HISTORY_KEY_FILE"] = @key.to_s
    records = @path.join("records.jsonl")
    lines = records.readlines
    # The selected parts still read successfully. Changing the section and
    # refreshing the public checksum leaves a mismatch at the sealed footer.
    lines[1] = lines[1].sub("Club", "Other club")
    lines[-1] = JSON.generate(sha256: Digest::SHA256.hexdigest(lines[0...-1].join)) + "\n"
    records.write(lines.join)
    assert_unverified_transfer_refused
  end

  test "expiry excludes the entire file from private review and extraction" do
    travel_to @deadline do
      report = @scratch.join("remaining.jsonl")
      assert_equal({ "removed" => 1, "hidden_file_head" => 1 }, review(report))
      refute_includes report.read, @parent.fetch("origin")
      output = @scratch.join("expired.bin")
      assert_raises(BoardMove::Invalid) { @selection.extract(@path, output) }
      refute output.exist?
      select_file(@other, 71).extract(@path, output)
      assert_equal "Second board", output.binread
    end
  end

  test "erasure binds the approval to the origin, ID and current encrypted records" do
    import
    initial = stored
    trial = @selection.remove_from_board
    assert_equal({ records: @parts.size, bytes: @bytes.bytesize }, trial.except(:approval))
    assert_match(/\A[a-f0-9]{64}\z/, trial.fetch(:approval))
    [select_file(@parent, 72), select_file(@other, 71)].each do |other|
      assert_raises(BoardMove::Invalid) { other.remove_from_board(apply: trial[:approval]) }
    end
    assert_raises(BoardMove::Invalid) { @selection.remove_from_board(apply: "0" * 64) }
    assert_equal initial, stored

    # Replace the same-length file in place, keeping IDs and counts stable.
    changed = attachment(@parent, 71, @bytes.reverse)
    scope = ImportedHistory.where(origin: @parent["origin"], original_id: 71,
      kind: [BoardMove::HiddenFile::HEAD, BoardMove::HiddenFile::PART])
    ids = scope.order(:id).ids
    ids.zip(changed).each { |id, row| scope.where(id: id).update_all(payload: JSON.generate(row)) }
    assert_raises(BoardMove::Invalid) { @selection.remove_from_board(apply: trial[:approval]) }
    current = @selection.remove_from_board
    refute_equal trial[:approval], current[:approval]
    assert_difference "MediaBudget.used", -@bytes.bytesize do
      assert_equal current, @selection.remove_from_board(apply: current[:approval])
    end
    assert_raises(BoardMove::Invalid) { @selection.remove_from_board(apply: current[:approval]) }
    assert_equal initial.except(*ids), stored
    assert_equal @retained, ImportedHistory.order(:id).map(&:transfer)
    assert_equal "Second file".bytesize + "Second board".bytesize, BoardUsage.new.attachments
  end

  private

  def assert_unverified_transfer_refused
    output, report = @scratch.join("unverified.bin"), @scratch.join("unverified.jsonl")
    assert_raises(BoardMove::Invalid) { @selection.extract(@path, output) }
    assert_raises(BoardMove::Invalid) { review(report) }
    refute output.exist?
    refute report.exist?
  end

  def directory(name) = @scratch.join(name).tap { |dir| dir.mkdir(0o700) }
  def review(path) = BoardMove::HistoryReview.write(@path, path)
  def select_file(row, id) = BoardMove::HiddenFileSelection.new("#{row.fetch('origin')}:#{id}")

  def parent(origin, kind, expires: nil)
    BoardMove::HistoryRecord.build({ "kind" => kind, "table" => "posts", "id" => 71, "time" => 1_600_000_000,
      "expires" => expires, "data" => { "post_text" => "Private post" } }.compact, engine: "phpbb33", origin: origin)
  end

  def attachment(parent, id, bytes)
    BoardMove::HiddenFile.each_record(parent: parent, id: id, name: "../untrusted.php", bytes: bytes).to_a
  end

  def stored
    ImportedHistory.order(:id).to_h { |row| [row.id, Digest::SHA256.hexdigest(row.payload_before_type_cast)] }
  end

  def import
    trial = BoardMove::Import.new(@path, source: "club")
    trial.run
    BoardMove::Import.new(@path, source: "club").run(apply: trial.approval)
  end

  def package(path, rows)
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "phpbb33")
        writer.add("forum", id: 1, name: "Talk")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      rows.each { |row| out.add_history(row, preserved: true) }
    end
  end
end
