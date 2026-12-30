require "test_helper"

class HiddenSmfPollTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("hidden-polls-")).realpath
    @previous = ENV["HISTORY_KEY_FILE"]
    key = @root.join("key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @owner = create_member(name: "Host", role: "owner")
    origin = SecureRandom.hex(16)
    @rows = [
      ["hidden_poll", 16, { "id_topic" => 1, "question" => "Private ballot", "hide_results" => 1, "max_votes" => 1 }],
      ["hidden_poll_choice", 1, { "id_choice" => 0, "label" => "Secret answer", "votes" => 1 }],
      ["hidden_poll_choice", 2, { "id_choice" => 1, "label" => "Alternative", "votes" => 0 }],
      ["hidden_poll_ballot", 1, { "id_member" => 13, "id_choice" => 0 }]
    ].map do |kind, id, fields|
      row = { "kind" => kind, "table" => BoardMove::HiddenSmfPoll::TABLES.fetch(kind),
        "time" => 1_600_000_100, "id" => id, "data" => fields.merge("id_poll" => 16) }
      BoardMove::HistoryRecord.build(row, engine: "smf21", origin: origin)
    end
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @previous
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a hidden poll survives staging and export without creating a poll or identifying voters on the web" do
    input = source.directory
    refute_includes input.join("records.jsonl").read, "Secret answer"
    check = BoardMove::Import.new(input, source: "lake")
    assert_no_difference "ImportedHistory.count" do
      check.run
    end
    BoardMove::StagedImport.new(input, source: "lake").resume!(apply: check.approval, batch_size: 1)
    assert_equal 4, ImportedHistory.count
    assert_empty ImportedHistory.reviewable
    assert_empty Poll.all
    assert_empty HistoricalPollVote.all
    assert_nil ImportedHistory.find_by!(kind: "hidden_poll_ballot").member_id
    refute_includes ImportedHistory.find_by!(kind: "hidden_poll").payload_before_type_cast, "Private ballot"
    sign_in(@owner)
    get admin_imported_histories_path("lake")
    assert_response :ok
    refute_includes response.body, "Secret answer"
    refute_includes response.body, "Private ballot"
    output = @root.join("out").tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(output)
    assert BoardMove::HistoryComparison.compare(input, output)[:ok]
    rows = []
    BoardMove::Package.new(output).each do |row|
      refute_includes %w[poll poll_ballot], row["type"]
      rows << row["record"] if row["type"] == "history"
    end
    assert_equal @rows, rows
  end

  test "native poll evidence cannot acquire live links, new fields, a changed profile or visible status" do
    row = @rows.first
    [{ "engine" => "mybb18" }, { "original" => { "member" => 1 } }, { "topic" => 1 },
      { "data" => row["data"].merge("hide_results" => 0) },
      { "data" => row["data"].merge("ip_address" => "excluded") },
      { "id" => 17 }, { "table" => "poll_votes" }].each do |attrs|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row.merge(attrs)) }
    end
  end

  private

  def source
    package = BoardMove::Package.new(@root.join("in").tap { |dir| dir.mkdir(0o700) })
    package.write("smf21") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "smf21")
        writer.add("forum", id: 14, name: "Gallery")
        writer.add("topic", id: 1, title: "Lakeside walk", pinned: false, locked: false)
        writer.add("post", id: 1, author: 13, name: "Marta", time: 1_600_000_100, body: "A photo")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 14, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 13, name: "Marta", time: 1_600_000_000, signature: "", status: "active")
      @rows.each { |record| out.add_history(record, preserved: true) }
    end
    package
  end
end
