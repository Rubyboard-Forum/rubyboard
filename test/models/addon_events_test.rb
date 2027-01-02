require "test_helper"

class AddonEventsTest < ActiveSupport::TestCase
  if Rubyboard::Addons["solved"]
    setup do
      @owner = create_member(name: "Host", role: "owner")
      @forum = Category.create!(name: "Club").forums.create!(name: "Workshop")
      @plugin = BoardExtension.install_addon!("solved")
      @addon = @plugin.server_addon
      @original = @addon.events.dup
      @calls = []
      Rubyboard::Addons::EVENTS.each do |name|
        @addon.on(name) { |record, plugin| @calls << [name, record, plugin] }
      end
    end

    teardown do
      @addon.events.replace(@original) if @original
    end

    test "events run once on commit while the add-on is active" do
      topic = @forum.start_topic(@owner, "Darkroom", "First post")
      assert_empty @calls
      @plugin.switch!(true)
      topic.transaction(requires_new: true) do
        topic.posts.create!(member: @owner, body: "Never published")
        assert_empty @calls
        raise ActiveRecord::Rollback
      end
      assert_empty @calls

      reply = topic.posts.create!(member: @owner, body: "Shutter timing")
      reply.update!(body: "Timer instructions")
      hidden = PostRemoval.change!(reply, actor: @owner, reason: "Check",
        revision: PostRemoval.revision(reply), restore: false)
      PostRemoval.change!(hidden, actor: @owner, reason: "Resolved",
        revision: PostRemoval.revision(hidden), restore: true)
      assert_equal %i[post_created post_changed post_hidden post_restored], @calls.map(&:first)
      assert @calls.all? { |_, row, plugin| row == reply && plugin == @plugin }

      @plugin.switch!(false)
      topic.posts.create!(member: @owner, body: "No subscriber")
      assert_equal 4, @calls.size
    end

    test "a selective split sends the exact IDs after both topics are ready" do
      topic = @forum.start_topic(@owner, "Timing", "How long?")
      replies = %w[Exposure Fixer Lens].map { |text| topic.posts.create!(member: @owner, body: text) }
      selected = [replies.first.id, replies.last.id]
      @plugin.switch!(true)

      fields = { operation: "split", revision: TopicTransfer.revision(topic.reload),
        title: "Optics", reason: "Separate question" }
      destination = TopicTransfer.new(@owner, topic, fields).apply!(selected_ids: selected)
      moves = @calls.select { |name, _, _| name == :replies_moved }
      assert_equal 1, moves.size
      _, event, addon = moves.first
      assert_equal @plugin, addon
      assert_equal [topic.id, destination.id, selected], [event.source_id, event.destination_id, event.selected_ids]
      assert_equal selected, destination.posts.ids
      assert_includes @calls.map(&:first), :topic_created
      destination.update!(title: "Lenses")
      destination.update!(forum: @forum.category.forums.create!(name: "General"))
      assert_equal %i[topic_changed topic_moved], @calls.last(2).map(&:first)
    end

    test "a callback error cannot make a committed reply look like a failed post" do
      topic = @forum.start_topic(@owner, "Timing", "How long?")
      @plugin.switch!(true)
      @addon.on(:post_created) { raise "Subscriber unavailable" }
      assert_difference "Post.count", 1 do
        assert_error_reported(RuntimeError) { topic.posts.create!(member: @owner, body: "Thirty seconds") }
      end
      assert_equal "Thirty seconds", topic.posts.last.body
    end
  end
end
