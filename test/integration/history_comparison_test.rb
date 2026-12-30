require "test_helper"
require "open3"

class HistoryComparisonTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("history-comparison-")).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @row = BoardMove::HistoryRecord.build({
      "table" => "reports", "kind" => "report", "id" => 77, "time" => 1_700_000_000,
      "actor" => 8, "member" => 42, "forum" => 1, "topic" => 3, "post" => 6,
      "data" => { "details" => "Private concern", "n" => 1, "active" => false, "note" => nil }
    }, engine: "rubyboard", origin: SecureRandom.hex(16))
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a read-back may reorder rows, rekey links and include new activity" do
    second = @row.merge("table" => "staff_notes", "kind" => "report_note")
    copy = BoardMove::HistoryRecord.remap(@row) { |_, id| id + 50 }
    copy["data"] = copy.fetch("data").to_a.reverse.to_h
    copy["original"] = copy.fetch("original").to_a.reverse.to_h
    extra = @row.merge("origin" => SecureRandom.hex(16), "engine" => "smf21")
    result = compare([@row, second], [second, extra, copy.to_a.reverse.to_h])
    assert result[:ok]
    assert_equal [2, 3, 2, 1], result.values_at(:before, :after, :matched, :added)
    assert result.keys.all?(Symbol)
    assert result.except(:ok).values.all?(Integer)
    refute_includes result.to_json, "Private concern"
    refute_includes result.to_json, @row["origin"]
  end

  test "identity and historical fields are checked independently of local links" do
    changes = [
      { "engine" => "phpbb33" }, { "time" => @row["time"] + 1 }, { "kind" => "warning" },
      { "data" => @row["data"].merge("n" => "1") },
      { "data" => @row["data"].except("note") },
      { "original" => @row["original"].merge("actor" => 99) },
      { "expires" => 1.day.from_now.to_i }
    ]
    baseline = changes.each_index.map { |i| @row.merge("id" => i + 1) }
    copies = baseline.zip(changes).map { |original, change| original.merge(change) }
    result = compare([*baseline, @row], [*copies, @row.merge("id" => 78)])
    refute result[:ok]
    assert_equal [7, 1, 1, 0], result.values_at(:modified, :missing, :added, :matched)
  end

  test "broken or newly attached links fail without changing content counts" do
    detached = @row.except("actor", "post")
    result = compare([@row, detached.merge("id" => 2)], [detached, @row.merge("id" => 2)])
    refute result[:ok]
    assert_equal [2, 2, 0, 0], result.values_at(:missing_links, :added_links, :modified, :matched)
  end

  test "duplicate identities on either side fail including duplicates of new records" do
    extra = @row.merge("id" => 99)
    result = compare([@row, @row], [@row, extra, extra, extra.merge("time" => 0)])
    refute result[:ok]
    assert_equal [1, 2, 1], result.values_at(:duplicates_before, :duplicates_after, :added)
  end

  test "empty or wholly expired history cannot certify a transfer" do
    refute compare([], [])[:ok]
    refute compare([], [@row])[:ok]
    deadline = 1.hour.from_now.to_i
    evidence = @row.merge("id" => 88, "kind" => "evidence", "expires" => deadline)
    before = write_package([evidence])
    mixed = write_package([@row, evidence])
    only_report = write_package([@row])
    extended = write_package([@row, evidence.merge("expires" => deadline + 60)])
    travel_to Time.at(deadline) do
      refute BoardMove::HistoryComparison.compare(before, only_report)[:ok]
      result = BoardMove::HistoryComparison.compare(mixed, only_report)
      assert result[:ok]
      assert_equal [1, 0, 1, 0], result.values_at(:expired_before, :expired_after, :matched, :missing)
      result = BoardMove::HistoryComparison.compare(only_report, mixed)
      assert result[:ok]
      assert_equal [1, 0], result.values_at(:expired_after, :added)
      result = BoardMove::HistoryComparison.compare(mixed, extended)
      refute result[:ok]
      assert_equal 1, result[:modified]
    end
  end

  test "validation completes for both packages and failures do not expose contents or paths" do
    before = write_package([@row])
    media = "private attachment"
    after = write_package([@row], media: media)
    assert BoardMove::HistoryComparison.compare(before, after)[:ok]
    after.join(Digest::SHA256.hexdigest(media)).binwrite("wrong")
    error = assert_raises(BoardMove::Invalid) { BoardMove::HistoryComparison.compare(before, after) }
    assert_includes error.message, "after package"
    refute_includes error.message, @root.to_s

    another = write_package([@row])
    another.join("records.jsonl").open("a") { |file| file.puts "Private concern" }
    error = assert_raises(BoardMove::Invalid) { BoardMove::HistoryComparison.compare(before, another) }
    refute_includes error.message, "Private concern"
    ENV.delete("HISTORY_KEY_FILE")
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryComparison.compare(before, another) }
  end

  test "the offline command prints only counts and fails if a protected record is missing" do
    before = write_package([@row])
    [true, false].each do |matching|
      after = write_package(matching ? [@row] : [])
      out, err, status = Open3.capture3({ "OFFLINE_COPY" => "yes" }, Gem.ruby,
        Rails.root.join("bin/forum-move").to_s, "compare-history", before.to_s, after.to_s)
      assert_empty err
      assert_equal matching, status.success?
      assert_equal matching, JSON.parse(out).fetch("ok")
      refute_includes out, "Private concern"
    end
  end

  private

  def compare(before, after)
    BoardMove::HistoryComparison.compare(write_package(before), write_package(after, engine: "smf21"))
  end

  def write_package(rows, engine: "rubyboard", media: nil)
    directory = @root.join(SecureRandom.hex(8)).tap { |path| path.mkdir(0o700) }
    BoardMove::Package.new(directory).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, engine)
        discussion.add("forum", id: 1, name: "Club")
        discussion.finish
      end
      out.image("attachment", media, id: 1, post: 6) if media
      rows.each { |row| out.add_history(row, preserved: true) }
    end
    directory
  end
end
