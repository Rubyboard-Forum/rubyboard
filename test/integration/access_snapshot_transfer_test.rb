require "test_helper"
require "open3"
require "board_move/access_snapshot_review"
require "board_move/history_review"
require "board_move/inventory"

class AccessSnapshotTransferTest < ActiveSupport::TestCase
  Review = BoardMove::AccessSnapshotReview

  setup do
    @root = Pathname.new(Dir.mktmpdir("archived-access-")).realpath
    @prior = ENV["HISTORY_KEY_FILE"]
    key = @root.join("history")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @rows = [
      { "type" => "access_group", "table" => "groups", "id" => 1, "name" => "Old group", "data" => {} },
      { "type" => "access_member", "table" => "user_group", "member" => 1, "group" => 1, "active" => true,
        "data" => { "user_id" => 1, "group_id" => 1, "user_pending" => 0 } },
      { "type" => "access_rule", "table" => "acl_groups", "group" => 1, "forum" => 1, "data" => { "auth_setting" => 1 } },
      { "type" => "access_ban", "table" => "banlist", "member" => 1, "active" => true, "data" => { "ban_reason" => "Private old note" } }
    ]
    @rows << @rows.third.deep_dup
    package = write("phpbb33", live: @rows)
    @approval = package.approval
    @before = package.directory
    @parts = snapshot
    @after = write("smf21", history: @parts).directory
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @prior
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "inert records stay separate from the current forum and belong only to the old package" do
    trial = move
    assert_no_difference %w[Member.count ImportedHistory.count MoveReceipt.count] do
      trial.run
    end
    move.run(apply: trial.approval)
    assert_equal 1, MoveReceipt.sole.retained("history")
    assert_equal "active", ArchiveIdentity.sole.status
    assert_empty Group.all
    assert_empty Membership.all
    assert_empty ForumGrant.all
    assert_empty ForumBan.all
    assert_empty ImportedAccessRecord.all
    assert_empty ImportedHistory.reviewable
    assert_empty Forum.visible_to(nil)
    row = ImportedHistory.sole
    assert_nil row.member_id
    assert_nil row.forum_id
    assert_not_includes row.payload_before_type_cast, @parts.first.dig("data", "payload")
    assert_not_includes @after.join("records.jsonl").read, "Private old note"
    assert_equal({ "phpbb33" => 1 }, ImportedHistory.access_snapshot_counts("club"))
    assert_equal 5, verify.dig(:checked, :archived_records)
    assert verify[:ok]
    reexport = folder
    BoardMove::Export.run(reexport)
    assert Review.compare(@before, reexport)[:ok]
    assert_equal({ "phpbb33" => 5 }, BoardMove::Inventory.report(reexport)[:archived_access_rows])
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(reexport, source: "duplicate").run }
    ImportedHistory.where(id: row.id).update_all(forum_id: Forum.sole.id)
    assert_equal 1, verify.dig(:differences, :changed_snapshot_parts)
    ImportedHistory.delete_all
    assert_equal 1, verify.dig(:differences, :missing_snapshot_parts)
  end

  test "comparison requires exact records, order, original engine and a unique package" do
    report = Review.compare(@before, @after)
    assert report[:ok]
    assert_equal 2, report.dig(:archived, "access_rule")
    assert_equal report[:original], report[:archived]
    changed = @rows.deep_dup
    changed.last["data"]["auth_setting"] = 0
    [snapshot(changed), snapshot(@rows.reverse), snapshot(@rows[0...-1]), snapshot(engine: "phpbb32"),
      @parts + snapshot, snapshot(approval: "1" * 64), []].each do |parts|
      result = Review.compare(@before, write("mybb18", history: parts).directory)
      assert_not result[:ok]
      assert_not_includes result.to_json, "Private old note"
      assert_not_includes result.to_json, @approval
    end
    unrelated = snapshot(approval: "2" * 64)
    assert Review.compare(@before, write("smf20", history: unrelated + @parts).directory)[:ok]
  end

  test "one check follows a real Rails export through a second move, even with other boards present" do
    @after = @before
    trial = move
    trial.run
    move.run(apply: trial.approval)
    other = write("mybb18", live: @rows.reverse)
    later = BoardMove::Import.new(other.directory, source: "other")
    later.run
    BoardMove::Import.new(other.directory, source: "other").run(apply: later.approval)
    via = folder
    BoardMove::Export.run(via)
    transfer = BoardMove::Package.new(via)
    records = []
    transfer.each { |row| records << row if BoardMove::AccessRecord.kind?(row) }
    returned = write("smf21", history: snapshot(records, engine: "rubyboard", approval: transfer.approval)).directory
    report = Review.compare(@before, returned, via: via, source: "club")
    assert report[:ok]
    assert report.dig(:earlier, :ok)
    assert_equal 2, report.dig(:earlier, :archived, "access_rule")
    assert_not_includes JSON.generate(report), "club"
    assert_not Review.compare(@before, returned, via: via, source: "other")[:ok]
    assert_not Review.compare(@before, returned, via: via, source: "missing")[:ok]
    assert_not Review.compare(other.directory, returned, via: via, source: "club")[:ok]
    assert_raises(BoardMove::Invalid) { Review.compare(@before, returned, via: @before, source: "club") }
    assert_raises(BoardMove::Invalid) { Review.compare(@before, returned, via: via, source: "bad name") }
  end

  test "only the dedicated review opens the original access rows and existing files are never replaced" do
    private_file = @root.join("review.jsonl")
    assert_equal 1, Review.write(@after, private_file).fetch(:snapshots)
    assert_equal 0o600, private_file.stat.mode & 0o777
    entries = private_file.readlines.map { |line| JSON.parse(line) }
    assert_equal @rows, entries.pluck("record")
    assert_equal [@parts.first["origin"]], entries.pluck("snapshot").uniq
    assert_equal ["phpbb33"], entries.pluck("engine").uniq
    assert_raises(Errno::EEXIST) { Review.write(@after, private_file) }
    assert_raises(BoardMove::Invalid) { Review.write(@after, @after.join("review")) }
    assert_raises(BoardMove::Invalid) { Review.write(@before, @root.join("empty")) }
    ordinary = @root.join("ordinary")
    assert_empty BoardMove::HistoryReview.write(@after, ordinary)
    assert_empty ordinary.read
    ENV.delete("HISTORY_KEY_FILE")
    assert_raises(BoardMove::Invalid) { Review.write(@after, @root.join("no-key")) }
    assert_not @root.join("no-key").exist?
  end

  test "offline command reports counts only and fails on a wrong or incomplete package" do
    output = @root.join("private")
    cli = Rails.root.join("bin/forum-move").to_s
    ["compare-access", "review-access"].each do |command|
      args = command == "compare-access" ? [@before, @after] : [@after, output]
      out, err, rc = Open3.capture3({ "OFFLINE_COPY" => nil }, cli, command, *args.map(&:to_s))
      assert_not rc.success?
      assert_match(/OFFLINE_COPY/, err)
      assert_empty out
      out, err, rc = Open3.capture3({ "OFFLINE_COPY" => "yes" }, cli, command, *args.map(&:to_s))
      assert rc.success?, err
      assert_not_includes out, "Private old note"
      assert_not_includes out, @approval
      assert_not_includes out, @parts.first["origin"]
    end
    assert_equal 5, output.readlines.size
    bad = write("smf21", history: snapshot(@rows.reverse)).directory
    out, _, rc = Open3.capture3({ "OFFLINE_COPY" => "yes" }, cli, "compare-access", @before.to_s, bad.to_s)
    assert_equal 1, rc.exitstatus
    assert_not JSON.parse(out).fetch("ok")
    bad.join("records.jsonl").open("a") { |f| f.write("incomplete\n") }
    assert_raises(BoardMove::Invalid) { Review.compare(@before, bad) }
    assert_raises(BoardMove::Invalid) { Review.write(bad, @root.join("bad")) }
    assert_not @root.join("bad").exist?
  end

  test "large snapshots survive staged resume and stay out of current access decisions" do
    large = @rows.deep_dup
    large.last["data"]["note"] = "☕" * 190_000
    parts = snapshot(large)
    assert_operator parts.size, :>, 2
    assert_raises(BoardMove::Invalid) { write("smf21", history: parts.drop(1)) }
    assert_raises(BoardMove::Invalid) { write("smf21", history: parts[0...-1]) }
    @after = write("smf21", history: parts).directory
    trial = move
    trial.run
    BoardMove::StagedImport.new(@after, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_equal parts.size, ImportedHistory.count
    assert_equal 1, verify.dig(:checked, :snapshots)
    assert verify[:ok]
    assert_equal "active", ArchiveIdentity.sole.status
    file = @root.join("many")
    Review.write(@after, file)
    assert_equal large, file.readlines.map { |line| JSON.parse(line)["record"] }
  end

  test "removal is scoped to one verified copy and does not change current access or the receipt" do
    large = @rows.deep_dup
    large.last["data"]["note"] = "☕" * 190_000
    parts = snapshot(large)
    @after = write("smf21", history: @parts + parts, live: @rows).directory
    trial = move
    trial.run
    move.run(apply: trial.approval)
    action = BoardMove::AccessSnapshotRemoval.new(source: "club", origin: parts.first["origin"])
    other = BoardMove::AccessSnapshotRemoval.new(source: "club", origin: @parts.first["origin"])
    digest = action.run.fetch(:approval)
    assert_equal 1 + parts.size, ImportedHistory.count
    assert_raises(BoardMove::Invalid) { other.run(apply: digest) }
    assert_raises(BoardMove::Invalid) { action.run(apply: "") }
    assert_raises(BoardMove::Invalid) { BoardMove::AccessSnapshotRemoval.new(source: "elsewhere", origin: parts.first["origin"]).run }
    assert_raises(BoardMove::Invalid) { BoardMove::AccessSnapshotRemoval.new(source: "club", origin: nil) }
    assert_no_difference %w[Group.count ImportedAccessRecord.count Membership.count MoveReceipt.count] do
      assert action.run(apply: digest)[:removed]
    end
    assert_equal @parts.first["origin"], ImportedHistory.sole.origin
    assert_equal parts.size, verify.dig(:differences, :missing_snapshot_parts)
    assert_raises(BoardMove::Invalid) { action.run(apply: digest) }
  end

  test "a changed, mislabelled or incomplete snapshot cannot be removed with the rehearsal token" do
    trial = move
    trial.run
    move.run(apply: trial.approval)
    action = BoardMove::AccessSnapshotRemoval.new(source: "club", origin: @parts.first["origin"])
    approval = action.run[:approval]
    history = ImportedHistory.all
    part = @parts.first.deep_dup
    part["data"]["approval"] = "f" * 64
    history.update_all(payload: JSON.generate(part))
    assert_raises(BoardMove::Invalid) { action.run(apply: approval) }
    history.update_all(member_id: ArchiveIdentity.sole.member_id)
    assert_raises(BoardMove::Invalid) { action.run }
    part["data"]["parts"] = 2
    history.update_all(member_id: nil, payload: JSON.generate(part))
    assert_raises(BoardMove::Invalid) { action.run }
    assert_equal 1, history.count
  end

  private

  def move = BoardMove::Import.new(@after, source: "club")
  def verify = BoardMove::AccessCheck.new(@after, source: "club").run
  def folder = @root.join(SecureRandom.hex(5)).tap { |directory| directory.mkdir(0o700) }

  def snapshot(rows = @rows, engine: "phpbb33", approval: @approval)
    BoardMove::AccessSnapshot.each_record(rows, engine: engine, approval: approval).to_a
  end

  def write(engine, live: [], history: [])
    package = BoardMove::Package.new(folder)
    package.write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 1, name: "Gallery")
        writer.add("topic", id: 1, title: "Lakeside walk", pinned: false, locked: false)
        writer.add("post", id: 1, author: 1, name: "Marta", time: 1_600_000_100, body: "A photo")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Marta", time: 1_600_000_000, signature: "", status: "active")
      live.each { |row| out.add(row["type"], **row.except("type")) }
      history.each { |part| out.add_history(part, preserved: true) }
    end
    package
  end
end
