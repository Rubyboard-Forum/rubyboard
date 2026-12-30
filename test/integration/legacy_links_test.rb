require "test_helper"

class LegacyLinksTest < ActionDispatch::IntegrationTest
  setup do
    @setting = ENV["RUBYBOARD_LEGACY_SOURCE"]
    @member = create_member
    @forum = Category.create!(name: "Club").forums.create!(name: "Old trips")
    @topic = @forum.start_topic(@member, "Secret lake", "A lovely day")
    @post = @topic.posts.first
    [@forum, @topic, @post].each do |record|
      ImportReference.create!(source: "club", original_id: 47, local_id: record.id, kind: record.model_name.singular)
    end
  end

  teardown { ENV["RUBYBOARD_LEGACY_SOURCE"] = @setting }

  test "old engines select forum, topic or exact post and recheck visibility" do
    {
      "phpbb" => %w[/viewforum.php?f=47 /viewtopic.php?f=47&t=47 /viewtopic.php?t=47&p=47],
      "smf" => %w[/index.php?board=47.0 /index.php?topic=47.30 /index.php?topic=47.msg47],
      "mybb" => %w[/forumdisplay.php?fid=47 /showthread.php?tid=47 /showthread.php?tid=47&pid=47]
    }.each do |engine, paths|
      ENV["RUBYBOARD_LEGACY_SOURCE"] = "#{engine}:club"
      @forum.update!(access_mode: "public")
      paths.zip([@forum, @topic, @post]).each do |path, record|
        get path
        assert_redirected_to record
      end
      @forum.update!(access_mode: "staff")
      paths.each do |path|
        get path
        assert_response :not_found
        assert_not_includes response.body, "Secret lake"
      end
    end
  end

  test "disabled links, wrong engine, removed posts and invalid parameters do not redirect" do
    ENV.delete("RUBYBOARD_LEGACY_SOURCE")
    get "/viewtopic.php?t=47"
    assert_response :not_found
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "phpbb:club"
    @post.update_column(:removed_at, Time.current)
    %w[/viewtopic.php?p=47 /viewtopic.php?t=47&p=na /viewtopic.php?t[]=47 /showthread.php?tid=47].each do |path|
      get path
      assert_response :not_found
    end
  end

  test "MyBB post and thread rewrites use the original IDs even after a merge" do
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "mybb:club"
    ["/forum-47.html", "/thread-47.html", "/post-47.html", "/thread-47-post-47.html"].zip(
      [@forum, @topic, @post, @post]
    ).each do |path, record|
      get path
      assert_response :found
      assert_redirected_to record
    end
    %w[/forum-47-page-3.html /forumdisplay.php?fid=47&page=3].each do |path|
      get path
      assert_redirected_to forum_path(@forum, page: 3)
    end
    %w[/thread-47-page-2.html /showthread.php?tid=47&page=2].each do |path|
      get path
      assert_redirected_to topic_path(@topic, page: 2)
    end
    owner = create_member(name: "Host", role: "owner")
    destination = @forum.start_topic(@member, "Trips", "Welcome")
    TopicTransfer.new(owner, @topic, operation: "merge", destination_id: destination.id,
      revision: TopicTransfer.revision(@topic), confirm: "1", reason: "Same discussion").apply!
    %w[/thread-47.html /showthread.php?tid=47 /imported/club/topic/47].each do |path|
      get path
      assert_redirected_to destination
    end
    get "/thread-47-post-47.html"
    assert_redirected_to @post
    follow_redirect!
    assert_redirected_to topic_path(destination, page: 1, anchor: "post-#{@post.id}")
    @forum.update!(access_mode: "staff")
    %w[/thread-47.html /post-47.html /imported/club/topic/47].each { |path| assert_unavailable(path) }
  end

  test "last and unread jumps use the visible topic and the current reader" do
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "mybb:club"
    hidden = @topic.posts.create!(member: @member, body: "Withdrawn")
    hidden.update_column(:removed_at, Time.current)
    %w[/thread-47-lastpost.html /showthread.php?tid=47&action=lastpost].each do |path|
      get path
      assert_redirected_to @post
    end
    get "/thread-47-newpost.html"
    assert_redirected_to @topic
    sign_in @member
    %w[/thread-47-newpost.html /showthread.php?tid=47&action=newpost].each do |path|
      get path
      assert_redirected_to unread_topic_path(@topic)
    end
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "smf:club"
    get "/index.php?topic=47.new"
    assert_redirected_to unread_topic_path(@topic)
    @forum.update!(access_mode: "staff")
    assert_unavailable "/index.php?topic=47.new"
  end

  test "SMF message permalinks and queryless paths follow only live readable posts" do
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "smf:club"
    get "/index.php/board,47.0.html"
    assert_redirected_to @forum
    get "/index.php/topic,47.60.html"
    assert_redirected_to @topic
    paths = %w[/index.php?msg=47 /index.php/topic,47.msg47.html /index.php?topic=47.msg47]
    paths.each do |path|
      get path
      assert_response :found
      assert_redirected_to @post
    end
    @forum.update!(access_mode: "staff")
    paths.each { |path| assert_unavailable(path) }
    @forum.update!(access_mode: "public")
    @topic.posts.create!(member: @member, body: "Another post")
    @post.update_column(:removed_at, Time.current)
    paths.each { |path| assert_unavailable(path) }
  end

  test "an old post number shared by two imports follows only the selected source" do
    staff = @forum.category.forums.create!(name: "Staff", access_mode: "staff")
    restricted = staff.start_topic(@member, "Meeting", "Minutes").posts.sole
    ImportReference.create!(source: "second", kind: "post", original_id: 47, local_id: restricted.id)
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "mybb:second"
    assert_unavailable "/post-47.html"
    assert_unavailable "/showthread.php?pid=47&source=club"
    get "/imported/club/post/47"
    assert_redirected_to @post
    sign_in create_member(name: "Host", role: "owner")
    get "/post-47.html"
    assert_redirected_to restricted
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "mybb:club"
    get "/post-47.html"
    assert_redirected_to @post
  end

  test "legacy routes reject ambiguous, malformed, unrelated and cross-engine targets" do
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "smf:club"
    %w[/index.php?msg=47&msg=47 /index.php?msg=47;msg=48 /index.php?msg=47;topic=47.0
      /index.php?topic=47.0;board=47 /index.php?msg=47;action=pm /index.php?msg[]=47
      /index.php?msg=9223372036854775808 /index.php?msg=047 /index.php?topic=0.msg47
      /index.php?msg=47;source=other /index.php/topic,47.0.html?msg=47 /thread-47.html
      /index.php?topic=47.msg /index.php?topic=47.msg47junk].each { |path| assert_unavailable(path) }
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "mybb:club"
    %w[/showthread.php?pid=47&tid=bad /showthread.php?tid=47&action=delete
      /showthread.php?pid=47&action=newpost /showthread.php?tid=47&page=0
      /showthread.php?tid=47&tid=48 /showthread.php?tid=47&source=other
      /thread-47.html?tid=47 /post-47.html?pid=47 /index.php?msg=47
      /index.php/board,47.0.html].each { |path| assert_unavailable(path) }
    ENV.delete("RUBYBOARD_LEGACY_SOURCE")
    assert_unavailable "/post-47.html"
  end

  private

  def assert_unavailable(path)
    get path
    assert_response :not_found, path
    assert_nil response.headers["Location"]
    assert_not_includes response.body, "Secret lake"
  end
end
