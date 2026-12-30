require "test_helper"

class SmfHistoryDetailsTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("smf-details-")).realpath
    @previous_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @host = create_member(name: "Host", role: "owner")
    @origin = SecureRandom.hex(16)
    @board_read = BoardMove::HistoryRecord.build({
      "kind" => "smf_board_read", "table" => "log_boards", "id" => 1, "time" => 0,
      "member" => 82, "forum" => 21, "post" => 30,
      "data" => { "id_member" => 82, "id_board" => 21, "id_msg" => 31, "anchor" => 30 }
    }, engine: "smf21", origin: @origin)
    @subscription = BoardMove::HistoryRecord.build({
      "kind" => "smf_subscription_history", "table" => "log_subscribed", "id" => 44, "time" => 1_500_000_000,
      "member" => 82, "data" => { "id_sublog"=>44, "id_subscribe"=>8, "id_member"=>82,
        "old_id_group"=>5, "start_time"=>1_500_000_000, "end_time"=>1_600_000_000,
        "status"=>0, "payments_pending"=>1, "reminder_sent"=>1 }
    }, engine: "smf21", origin: SecureRandom.hex(16))
    @spider = BoardMove::HistoryRecord.build({
      "kind"=>"smf_spider_stat", "table"=>"log_spider_stats", "id"=>1, "time"=>1_500_000_000,
      "data"=>{ "stat_date"=>"2021-01-02", "id_spider"=>3, "page_hits"=>123, "last_seen"=>1_500_000_000 }
    }, engine:"smf21", origin:SecureRandom.hex(16))
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @previous_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a full board visit rebases across reordered post IDs without marking topics read and remains private" do
    source = package
    trial = BoardMove::Import.new(source, source: "smf-visit")
    assert_no_difference "ImportedHistory.count" do
      trial.run
    end
    BoardMove::Import.new(source, source: "smf-visit").run(apply: trial.approval)
    assert_equal 3, ImportedHistory.count
    assert_empty ImportedHistory.reviewable
    assert_empty ReadMark.all
    assert_empty TopicFollow.all
    assert_empty Alert.all
    record = ImportedHistory.find_by!(kind: "smf_board_read")
    forum = Forum.find(record.forum_id)
    anchor = Post.where(topic_id: forum.topics.select(:id)).maximum(:id)
    assert_equal anchor, record.post_id
    refute_equal ImportReference.find_by!(source:"smf-visit",kind:"post",original_id:30).local_id, record.post_id
    assert_equal @board_read["data"], record.fields
    refute_includes record.payload_before_type_cast, '"id_msg":31'
    code = ArchiveIdentity.sole.issue!(@host, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
    forum.update!(access_mode: "public")
    assert Topic.unread_by(member).where(forum: forum).exists?
    refute ForumTree.new(member).summary(forum).unread
    forum.start_topic(member, "New fixture", "A later post")
    assert ForumTree.new(member).summary(forum).unread

    returned = @root.join("returned").tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(returned)
    selected = []
    BoardMove::Package.new(returned).each do |row|
      selected << row.fetch("record") if row["type"]=="history" && BoardMove::SmfHistoryDetails::KINDS.include?(row.dig("record","kind"))
    end
    assert_equal 3, selected.size
    assert_equal anchor, selected.find { |row| row["kind"]=="smf_board_read" }["post"]
    assert_equal @subscription["data"], selected.find { |row| row["kind"]=="smf_subscription_history" }["data"]

    AccountClosure.reapply!(member, confirmation: member.name)
    assert_equal ["smf_spider_stat"], ImportedHistory.pluck(:kind)
  end

  test "strict evidence validation and safe partial boundary" do
    [@board_read.merge("data"=>@board_read["data"].merge("anchor"=>32)),
      @subscription.merge("data"=>@subscription["data"].merge("vendor_ref"=>"not permitted")),
      @spider.merge("data"=>@spider["data"].merge("page_hits"=>"5"))].each do |row|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row) }
    end
    frontier = BoardMove::SmfHistoryDetails::Frontier.new([[10,100],[30,101],[20,102]])
    assert_equal [10,100], frontier.through(20)
    assert_equal [20,102], frontier.through(30)
    assert_nil frontier.through(25)
  end

  private

  def package
    dir = @root.join("source").tap { |d| d.mkdir(0o700) }
    BoardMove::Package.new(dir).write("smf21") do |pkg|
      BoardTransfer.new_file(pkg.discussions) do |file|
        out = BoardTransfer::Writer.new(file,"smf21")
        out.add("forum",id:21,name:"Lakes")
        out.add("topic",id:83,title:"First topic",pinned:false,locked:false)
        out.add("post",id:30,author:82,name:"Marta",time:1_500_000_100,body:"Third native post")
        out.add("topic",id:84,title:"Second topic",pinned:false,locked:false)
        out.add("post",id:10,author:82,name:"Marta",time:1_500_000_010,body:"First native post")
        out.add("post",id:20,author:82,name:"Marta",time:1_500_000_020,body:"Second native post")
        out.finish
      end
      pkg.add("section",id:1,name:"Group",position:1)
      pkg.add("branch",id:21,section:1,parent:0,position:1,description:"",access:"review")
      pkg.add("member",id:82,name:"Marta",time:1_500_000_000,signature:"",status:"active")
      [@board_read,@subscription,@spider].each { |row| pkg.add_history(row,preserved:true) }
    end
    dir
  end
end
