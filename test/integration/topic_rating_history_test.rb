require "test_helper"

class TopicRatingHistoryTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("rating-history-")).realpath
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

  test "private ratings retain mapped identities until account closure and then remain inert evidence" do
    source = @root.join("source").tap { |directory| directory.mkdir(0o700) }
    original = BoardMove::HistoryRecord.build({ "kind" => "topic_rating", "table" => "threadratings", "id" => 205,
      "time" => 0, "member" => 32, "topic" => 45, "data" => { "rid" => 205, "uid" => 32, "tid" => 45, "rating" => 4 } },
      engine: "mybb18", origin: SecureRandom.hex(16))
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
      out.add("member", id: 32, name: "Dave", time: 1_600_000_000, signature: "", status: "active")
      out.add_history(original, preserved: true)
    end
    assert_no_difference "ImportedHistory.count" do
      @trial = BoardMove::Import.new(source, source: "ratings")
      @trial.run
    end
    BoardMove::Import.new(source, source: "ratings").run(apply: @trial.approval)
    stored = ImportedHistory.sole
    assert_equal Topic.sole.id, stored.topic_id
    assert_equal ImportReference.find_by!(source: "ratings", kind: "author", original_id: 32).local_id, stored.member_id
    assert_equal original["data"], stored.fields
    refute_includes stored.payload_before_type_cast, '"rating":4'
    assert_empty PostThank.all
    assert_empty Alert.all
    assert_equal stored.member_id, exported_rating("before")["member"]

    identity = ArchiveIdentity.find_by!(member_id: stored.member_id)
    code = identity.issue!(@owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_nil stored.reload.member_id
    returned = exported_rating("after")
    refute returned.key?("member")
    assert_equal original["original"], returned["original"]
    assert_equal original["data"], returned["data"]
    assert_equal stored.topic_id, returned["topic"]
  end

  test "native proof is private native metadata and cannot be accepted as portable history" do
    proof = BoardMove::HistoryRecord.build({ "kind" => "topic_rating_binding", "table" => "topic_rating_binding", "id" => 1,
      "time" => 0, "data" => { "record_id" => 2, "signature" => "a" * 64, "vote" => 7 } },
      engine: "mybb18", origin: SecureRandom.hex(16))
    assert BoardMove::HistoryRecord::NATIVE_ONLY.include?(proof["kind"])
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(proof.merge("engine" => "smf21")) }
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(proof.merge("data" => proof["data"].merge("ipaddress" => "bad"))) }
  end

  private

  def exported_rating(name)
    destination = @root.join(name).tap { |directory| directory.mkdir(0o700) }
    BoardMove::Export.run(destination)
    found = []
    BoardMove::Package.new(destination).each do |row|
      found << row["record"] if row["type"] == "history" && row.dig("record", "kind") == "topic_rating"
    end
    assert_equal 1, found.size
    found.first
  end
end
