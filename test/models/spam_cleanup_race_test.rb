require "test_helper"

class SpamCleanupRaceTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    suffix = SecureRandom.hex(5)
    @owner = create_member(name: "Host#{suffix}", role: "owner")
    @moderator = create_member(name: "Steward#{suffix}")
    @writer = create_member(name: "Writer#{suffix}")
    @category = Category.create!(name: "Club #{suffix}")
    @forum = @category.forums.create!(name: "General", access_mode: "public")
    @private = @category.forums.create!(name: "Private", access_mode: "staff")
    @group = Group.create!(name: "Stewards #{suffix}")
    @group.members << @moderator
    @forum.forum_grants.create!(group: @group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@writer, "Spam topic", "Spam")
    @post = @topic.posts.first
  end

  teardown do
    SpamCleanupItem.where(spam_cleanup_batch_id: SpamCleanupBatch.where(member: @writer).select(:id)).delete_all
    SpamCleanupBatch.where(member: @writer).delete_all
    Post.with_removed.where(member: @writer).delete_all
    ModerationEvent.where(actor_id: [@moderator.id, @owner.id]).delete_all
    @topic.destroy!
    @forum.destroy!
    @private.destroy!
    @category.destroy!
    @group.destroy!
    [@writer, @moderator, @owner].each(&:destroy!)
  end

  test "a forum move and cleanup cannot both commit from the same previews" do
    listing = SpamCleanup.list_token(@moderator, [@post])
    cleanup = SpamCleanup.select(@moderator, [@post.id.to_s], listing).token
    movement = { operation: "move", forum_id: @private.id, confirm: "1",
      reason: "Reorganise", revision: TopicTransfer.revision(@topic) }
    ready = Queue.new
    start = Queue.new
    actions = [
      -> { SpamCleanup.commit!(@moderator, cleanup, "Spam") },
      -> { TopicTransfer.new(@owner, Topic.find(@topic.id), movement).apply! }
    ]
    workers = actions.map do |action|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready.push(true)
          start.pop
          action.call
          :committed
        rescue SpamCleanup::Changed, TopicTransfer::Invalid
          :rejected
        end
      end
    end
    workers.size.times { ready.pop }
    workers.size.times { start.push(true) }
    cleanup_result, movement_result = workers.map(&:value)
    assert_equal [:committed, :rejected], [cleanup_result, movement_result].sort
    if movement_result == :committed
      assert_equal @private.id, @topic.reload.forum_id
      assert Post.exists?(@post.id)
      assert_empty SpamCleanupBatch.where(member: @writer)
    else
      assert_equal @forum.id, @topic.reload.forum_id
      assert Post.removed.exists?(@post.id)
      assert_equal 1, SpamCleanupBatch.where(member: @writer).count
    end
  end
end
