require "test_helper"
require "open3"

class MessageCasesTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("offline-cases-")).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    @old_flag = ENV.delete("PRESERVE_MESSAGE_REPORTS")
    key = @root.join("history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @host = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Writer")
    @reader = create_member(name: "Reader")
    @forum = Category.create!(name: "Club").forums.create!(name: "Board")
    @forum.start_topic(@writer, "Welcome", "Join us")
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    ENV["PRESERVE_MESSAGE_REPORTS"] = @old_flag
    FileUtils.remove_entry_secure(@root)
  end

  test "opt-in survives a staged move without creating another complaint or exposing its participants" do
    original = submit("Private testimony")
    other = create_member(name: "CoReader")
    MessageReportConflict.create!(member: other, message_report: original)
    resolved = submit("Earlier complaint")
    MessageReport.resolve!(@host, resolved.id, "handled")
    expired = submit("Deleted testimony")
    expired.update_columns(created_at: 91.days.ago)
    # Remove the independent mailbox originals before checking report privacy.
    PrivateMessage.delete_all
    refute records(export("default")).any?
    ENV["PRESERVE_MESSAGE_REPORTS"] = "yes"
    source = export("selected")
    rows = records(source)
    assert_equal 2, rows.size
    assert_equal [other.id], JSON.parse(rows.first.dig("data", "excluded_reviewers"))
    assert_equal original.expires_at.to_i, rows.first["expires"]
    assert_equal "handled", rows.last.dig("data", "outcome")
    refute_includes source.join("records.jsonl").read, "testimony"
    trial = BoardMove::Import.new(source, source: "lake")
    assert_no_difference "MessageReport.count" do
      trial.run
      assert_empty ImportedHistory.where(kind: BoardMove::MessageCases::KINDS)
      BoardMove::StagedImport.new(source, source: "lake").resume!(apply: trial.approval, batch_size: 1)
    end
    saved = ImportedHistory.where(kind: BoardMove::MessageCases::KINDS).order(:id)
    assert_equal rows, saved.map(&:transfer)
    refute_includes saved.map(&:payload_before_type_cast).join, "testimony"
    assert_empty ImportedHistory.reviewable.where(kind: BoardMove::MessageCases::KINDS)
    sign_in(@reader)
    get admin_import_audit_path("lake")
    assert_response :forbidden
    delete session_path
    sign_in(@host)
    get admin_import_audit_path("lake")
    assert_response :success
    assert_select ".case-audit", /2 message reports/
    refute_includes response.body, "Private testimony"
    get admin_imported_histories_path("lake", kind: BoardMove::MessageCases::REPORT)
    assert_response :not_found
    ENV.delete("PRESERVE_MESSAGE_REPORTS")
    returned = export("return")
    assert_equal rows, records(returned)
    output = @root.join("ordinary")
    BoardMove::HistoryReview.write(returned, output)
    refute_includes output.read, "testimony"
    refute_includes output.read, "Earlier complaint"
    check_index(returned, rows)
    travel_to(original.expires_at + 1.minute) do
      assert_empty records(export("late"))
      assert_equal 2, ImportedHistory.where(kind: BoardMove::MessageCases::KINDS).count
      ImportedHistory.purge_expired!
      assert_empty ImportedHistory.where(kind: BoardMove::MessageCases::KINDS)
      assert_equal({}, BoardMove::CaseReview.write(returned, @root.join("late-index")))
    end
  end

  test "foreign identities, altered expiration and invalid case shapes are rejected" do
    submit("Confidential")
    ENV["PRESERVE_MESSAGE_REPORTS"] = "yes"
    row = records(export("case")).sole
    data = row.fetch("data")
    [{"expires" => row["expires"] + 1}, {"engine" => "phpbb33"}, {"actor" => 1, "original" => {"actor" => 1}},
      {"data" => data.merge("excluded_reviewers" => "[1,1]")}, {"data" => data.merge("reviewer_id" => @writer.id)},
      {"data" => data.merge("extra_field" => "not supported")}, {"data" => data.merge("outcome" => "handled")}].each do |change|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row.merge(change)) }
    end
    ENV.delete("HISTORY_KEY_FILE")
    assert_raises(BoardMove::Invalid) { export("no-key") }
  end

  private

  def submit(body)
    letter = PrivateMessage.create!(sender: @writer, recipient: @reader, body: body, submission_key: SecureRandom.hex(16))
    MessageReport.submit!(@reader, letter.id, "privacy")
  end

  def export(name)
    directory = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(directory)
    directory
  end

  def records(path)
    rows = []
    BoardMove::Package.new(path).each do |entry|
      rows << entry["record"] if entry["type"] == "history" && BoardMove::MessageCases::KINDS.include?(entry["record"]["kind"])
    end
    rows
  end

  def check_index(source, rows)
    index = @root.join("index")
    command = [Rails.root.join("bin/forum-move").to_s, "review-cases", source.to_s]
    stdout, stderr, status = Open3.capture3({ "OFFLINE_COPY" => "yes" }, *command, index.to_s)
    assert status.success?, stderr
    assert_equal({ "handled" => 1, "open" => 1 }, JSON.parse(stdout.lines.first)["cases"])
    assert_equal 0o600, index.stat.mode & 0o777
    refute_match(/testimony|excluded_reviewers|reporter_id|author_id/, stdout + index.read)
    ref = JSON.parse(index.read.lines.first).fetch("reference")
    selected = @root.join("selected-case")
    stdout, stderr, status = Open3.capture3({ "OFFLINE_COPY" => "yes" }, *command, selected.to_s, "--case", ref)
    assert status.success?, stderr
    assert_equal rows.first, JSON.parse(selected.read)
    assert_equal 0o600, selected.stat.mode & 0o777
    refute_includes stdout, "testimony"
    missing = @root.join("missing")
    assert_raises(BoardMove::Invalid) { BoardMove::CaseReview.write(source, missing, selection: ref + "9") }
    assert_not missing.exist?
    assert_raises(BoardMove::Invalid) { BoardMove::CaseReview.write(source, missing, selection: "*") }
    assert_raises(BoardMove::Invalid) { BoardMove::CaseReview.write(source, source.join("index")) }
    assert_raises(Errno::EEXIST) { BoardMove::CaseReview.write(source, selected, selection: ref) }
  end
end
