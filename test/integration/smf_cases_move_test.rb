require "test_helper"

class SmfCasesMoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("smf-cases-test-")).realpath
    @previous_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @origin = SecureRandom.hex(16)
    @owner = create_member(name: "Host", role: "owner")
    @queue = record(BoardMove::SmfCases::QUEUE, "approval_queue", 1,
      { "id_msg" => 30, "id_attach" => 0, "id_event" => 0 }, "post" => 30)
    @notice = record(BoardMove::SmfCases::NOTICE, "log_member_notices", 9,
      { "id_notice" => 9, "subject" => "Private historical message", "body" => "Literal [b]private warning[/b]\r\n&raquo;" })
    @warning = record("warning", "log_comments", 41,
      { "id_comment" => 41, "comment_type" => "warning", "id_notice" => 9, "id_recipient" => 82,
        "body" => "Original historical warning reason" }, "member" => 82)
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @previous_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "private SMF cases import and return without activating approvals or delivering warning notices" do
    source = package
    trial = BoardMove::Import.new(source, source: "smf-case")
    assert_no_difference "ImportedHistory.count" do
      trial.run
    end
    assert_difference "ImportedHistory.count", 3 do
      BoardMove::Import.new(source, source: "smf-case").run(apply: trial.approval)
    end
    notice = ImportedHistory.find_by!(kind: BoardMove::SmfCases::NOTICE)
    queue = ImportedHistory.find_by!(kind: BoardMove::SmfCases::QUEUE)
    warning = ImportedHistory.find_by!(kind: "warning")
    assert_equal notice.origin, warning.origin
    assert_equal notice.original_id, warning.fields["id_notice"]
    assert_equal @notice["data"], notice.fields
    refute_includes notice.payload_before_type_cast, "private warning"
    assert_equal [warning.id], ImportedHistory.reviewable.pluck(:id)
    assert_equal @queue["data"], queue.fields
    refute_nil queue.post_id
    assert_nil notice.member_id
    assert_empty PostReview.all
    assert_empty Alert.all
    assert_empty PrivateMessage.all
    assert_empty ImportedMessage.all
    assert_empty Report.all
    assert_empty ForumBan.all
    archive_account = Member.find(warning.member_id)
    refute archive_account.login_allowed?
    returned = @root.join("returned").tap { |d| d.mkdir(0o700) }
    BoardMove::Export.run(returned)
    records = []
    BoardMove::Package.new(returned).each do |row|
      next unless row["type"] == "history"
      field = row.fetch("record")
      records << field if field && field["origin"] == @origin
    end
    assert_equal [@notice, @queue, @warning].sort_by { |row| row["kind"] }.map { |row| row.except(*BoardMove::HistoryRecord::LINKS) },
      records.sort_by { |row| row["kind"] }.map { |row| row.except(*BoardMove::HistoryRecord::LINKS) }
    assert_equal queue.post_id, records.find { |row| row["kind"] == BoardMove::SmfCases::QUEUE }["post"]
    assert_equal warning.member_id, records.find { |row| row["kind"] == "warning" }["member"]
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(source, source: "other-case").run }
  end

  test "case records reject invented recipients, inconsistent original IDs and unknown payload fields" do
    [@notice.merge("member" => 82, "original" => { "member" => 82 }),
      @notice.merge("id" => 8), @queue.merge("original" => { "post" => 31 }),
      @queue.merge("data" => @queue["data"].merge("id_event" => 3)),
      @queue.merge("data" => @queue["data"].merge("automatic" => true)),
      @notice.merge("engine" => "mybb18")].each do |row|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row) }
    end
  end

  private

  def record(kind, table, id, fields, links = {})
    BoardMove::HistoryRecord.build({ "kind" => kind, "table" => table, "id" => id, "time" => 0,
      "data" => fields }.merge(links), engine: "smf21", origin: @origin)
  end

  def package
    dir = @root.join("source").tap { |d| d.mkdir(0o700) }
    BoardMove::Package.new(dir).write("smf21") do |pkg|
      BoardTransfer.new_file(pkg.discussions) do |file|
        out = BoardTransfer::Writer.new(file, "smf21")
        out.add("forum", id: 21, name: "Lakes")
        out.add("topic", id: 83, title: "First topic", pinned: false, locked: false)
        out.add("post", id: 30, author: 82, name: "Marta", time: 1_500_000_100, body: "Native post")
        out.finish
      end
      pkg.add("section", id: 1, name: "Club", position: 1)
      pkg.add("branch", id: 21, section: 1, parent: 0, position: 1, description: "", access: "review")
      pkg.add("member", id: 82, name: "Marta", time: 1_500_000_000, signature: "", status: "active")
      [@queue, @notice, @warning].each { |row| pkg.add_history(row, preserved: true) }
    end
    dir
  end
end
