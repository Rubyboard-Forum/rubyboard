require "test_helper"

class TopicViewsTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member
    @forum = Category.create!(name: "Club").forums.create!(name: "Trips")
    @topic = @forum.start_topic(@member, "Lake", "Swans")
  end

  test "a guest and a member can view a topic without bumping it" do
    @topic.update!(view_count: 21_030)
    before = @topic.reload.updated_at
    get topic_path(@topic)
    assert_response :ok
    assert_equal 21_031, @topic.reload.view_count
    sign_in(@member)
    get topic_path(@topic)
    assert_response :ok
    get forum_path(@forum)
    assert_select ".bar.list span", text: "Views"
    assert_select ".row .topic-views", text: "21,032"
    assert_select ".mobile-topic-counts", text: /Replies 0 · Views 21,032/
    assert_equal 21_032, @topic.reload.view_count
    assert_equal before, @topic.updated_at
  end

  test "requests without an opened page and prefetches leave the counter alone" do
    head topic_path(@topic)
    assert_response :ok
    get activity_topic_path(@topic, after: 0)
    assert_response :ok
    %w[Sec-Purpose Purpose X-Moz].each do |header|
      get topic_path(@topic), headers: { header => "prefetch" }
      assert_response :ok
    end
    sign_in(@member)
    get unread_topic_path(@topic)
    assert_response :redirect
    assert_equal 0, @topic.reload.view_count
  end

  test "read-only and inaccessible topics never gain views" do
    BoardSetting.current.update!(read_only: true)
    get topic_path(@topic)
    assert_response :ok
    BoardSetting.current.update!(read_only: false)
    @forum.update!(access_mode: "staff")
    get topic_path(@topic)
    assert_response :not_found
    assert_equal 0, @topic.reload.view_count
  end

  test "stale topic objects do not overwrite each other's increments" do
    earlier = Topic.find(@topic.id)
    @topic.record_view
    earlier.record_view
    assert_equal 2, @topic.reload.view_count
    @topic.update_column(:view_count, Topic::MAX_VIEWS)
    earlier.record_view
    assert_equal Topic::MAX_VIEWS, @topic.reload.view_count
  end

  test "the private content comparison locates a changed total even when the discussion still matches" do
    Dir.mktmpdir do |dir|
      before, after = %w[before after].map { |name| Pathname(dir).realpath.join(name).tap { |path| path.mkdir(0o700) } }
      BoardMove::Export.run(before)
      @topic.record_view
      BoardMove::Export.run(after)
      result = BoardMove::ContentComparison.compare(before, after)
      assert_not result[:exact_content]
      assert_equal({ matched: 0, missing: 1, added: 1 }, result[:comparisons]["topic_views"])
      assert_equal 1, result[:comparisons]["topic"][:matched]
    end
  end

  test "old transfers still work but invalid view fields do not" do
    Dir.mktmpdir do |dir|
      path = Pathname(dir).realpath.join("topics")
      BoardTransfer.new_file(path) do |file|
        out = BoardTransfer::Writer.new(file, "phpbb33")
        out.add("forum", id: 1, name: "Old")
        [nil, 2.5, -1, "12", 2**63, false].each do |value|
          assert_raises(BoardTransfer::Invalid) do
            out.add("topic", id: 1, pinned: false, locked: false, title: "Test", views: value)
          end
        end
        out.add("topic", id: 1, pinned: false, locked: false, title: "Old totals")
        out.add("post", id: 1, author: 0, time: 1600000000, name: "Guest", body: "Old")
        out.finish
      end
      job = BoardTransfer::Import.new(path, source: "old")
      job.run
      BoardTransfer::Import.new(path, source: "old").run(apply: job.approval)
      assert_equal 0, Topic.find_by!(title: "Old totals").view_count
      path.write(path.read.sub('"title":"Old totals"', '"title":"Old totals","views":-1'))
      error = assert_raises(BoardTransfer::Invalid) { BoardTransfer::Reader.new(path).each { |_| } }
      assert_match(/Bad topic record/, error.message)
    end
  end
end
