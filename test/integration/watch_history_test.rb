require "test_helper"

class WatchHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("watches-")).realpath
    @old = ENV.to_h.slice("HISTORY_KEY_FILE", "RESTORE_WATCHES")
    key = @root.join("key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @owner = create_member(name: "Host", role: "owner")
    @row = BoardMove::HistoryRecord.build({
      "kind" => "watch_state", "table" => "threadsubscriptions", "id" => 350, "time" => 1_512_345_678,
      "member" => 82, "topic" => 83,
      "data" => { "sid" => 350, "uid" => 82, "tid" => 83, "dateline" => 1_512_345_678 }
    }, engine: "mybb18", origin: SecureRandom.hex(16))
  end

  teardown do
    %w[HISTORY_KEY_FILE RESTORE_WATCHES].each { |key| ENV[key] = @old[key] }
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "private date follows its mapped identities, creates no subscription and ends at closure" do
    input = incoming
    trial = BoardMove::Import.new(input, source: "watches")
    assert_no_difference "ImportedHistory.count" do
      trial.run
    end
    BoardMove::StagedImport.new(input, source: "watches").resume!(apply: trial.approval, batch_size: 1)
    assert_empty TopicFollow.all
    assert_empty Alert.all
    assert_empty AlertMail.all
    saved = ImportedHistory.sole
    assert_equal @row["data"], saved.fields
    refute_includes saved.payload_before_type_cast, "1512345678"
    assert_equal ArchiveIdentity.sole.member_id, saved.member_id
    assert_equal Topic.sole.id, saved.topic_id
    assert_empty ImportedHistory.reviewable
    sign_in(@owner)
    get admin_imported_histories_path("watches", kind: "watch_state")
    assert_response :not_found

    destination = @root.join("returned").tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(destination)
    returned = @root.join("review.jsonl")
    assert_equal({ "watch_state" => 1 }, BoardMove::HistoryReview.write(destination, returned))
    assert_equal @row.merge("member" => saved.member_id, "topic" => saved.topic_id), JSON.parse(returned.read)
    code = ArchiveIdentity.sole.issue!(@owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_empty ImportedHistory.all
  end

  test "engine, source identities, status and date are bound independently of remapped links" do
    [{ "engine" => "phpbb33" }, { "id" => 7 }, { "time" => 0 }, { "expires" => 1_700_000_000 },
      { "data" => @row["data"].merge("uid" => 123) }, { "data" => @row["data"].merge("notification" => 1) }].each do |change|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(@row.merge(change)) }
    end
    [2, "0", true, nil].each do |flag|
      assert_raises(BoardMove::Invalid) do
        BoardMove::HistoryRecord.build({ "kind" => "watch_state", "table" => "forums_watch", "id" => 1,
          "member" => 1, "forum" => 2, "time" => 0, "data" => { "user_id" => 1, "forum_id" => 2, "notify_status" => flag } },
          engine: "phpbb32", origin: @row["origin"])
      end
    end
  end

  test "a missing link or two earlier snapshots cannot supply a new subscription date" do
    ENV["RESTORE_WATCHES"] = "yes"
    restore = BoardMove::WatchHistory::Restore.new(nil, "mybb18")
    [@row, @row.merge("origin" => SecureRandom.hex(16)), @row.except("topic")].each do |entry|
      restore.observe("type" => "history", "record" => entry)
    end
    assert_empty restore.fields("threadsubscriptions", { "member" => 82, "topic" => 83 })
    assert_equal({ restored: 0, conflicts: 2, skipped: 1 }, restore.counts)
  end

  test "a current SMF subscription supersedes a historical unread mute" do
    ENV["RESTORE_WATCHES"] = "yes"
    restore = BoardMove::WatchHistory::Restore.new(nil, "smf21")
    mute = BoardMove::HistoryRecord.build({ "kind" => "watch_state", "table" => "log_topics", "id" => 1,
      "member" => 10, "topic" => 20, "time" => 0,
      "data" => { "id_member" => 10, "id_topic" => 20, "id_msg" => 0, "unwatched" => 1 }
    }, engine: "smf21", origin: @row["origin"])
    restore.observe("type" => "history", "record" => mute)
    restore.observe("type" => "follow", "kind" => "subscription", "member" => 10, "topic" => 20)
    assert_empty restore.fields("log_topics", { "member" => 10, "topic" => 20 })
    assert_equal 1, restore.counts[:skipped]
  end

  private

  def incoming
    dir = @root.join("source").tap { |d| d.mkdir(0o700) }
    BoardMove::Package.new(dir).write("mybb18") do |pkg|
      BoardTransfer.new_file(pkg.discussions) do |file|
        out = BoardTransfer::Writer.new(file, "mybb18")
        out.add("forum", id: 21, name: "Lakes")
        out.add("topic", id: 83, title: "Hidden Lake", pinned: false, locked: false)
        out.add("post", id: 1, author: 82, name: "Marta", time: 1_500_000_100, body: "A walk")
        out.finish
      end
      pkg.add("section", id: 1, name: "Group", position: 1)
      pkg.add("branch", id: 21, section: 1, parent: 0, position: 1, description: "", access: "staff")
      pkg.add("member", id: 82, name: "Marta", time: 1_500_000_000, signature: "", status: "active")
      pkg.add_history(@row, preserved: true)
    end
    dir
  end
end
