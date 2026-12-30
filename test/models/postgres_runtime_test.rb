require "test_helper"

class PostgresRuntimeTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    skip "PostgreSQL locking semantics" unless ApplicationRecord.with_connection { |db| db.adapter_name == "PostgreSQL" }

    suffix = SecureRandom.hex(5)
    @author = create_member(name: "Author#{suffix}")
    @reader = create_member(name: "Reader#{suffix}")
    @category = Category.create!(name: "Club #{suffix}")
    @parent = @category.forums.create!(name: "Parent")
    @forum = @category.forums.create!(name: "Discussion", parent: @parent)
    @topic = @forum.start_topic(@author, "Discussion", "First post")
  end

  teardown do
    if @reader
      AlertMail.where(member: @reader).delete_all
      Alert.where(member: @reader).delete_all
    end
    if @topic
      Post.where(topic: @topic).delete_all
      @topic.destroy!
    end
    @forum&.destroy!
    @parent&.destroy!
    @category&.destroy!
    @author&.destroy!
    @reader&.destroy!
  end

  test "a reply cannot use an inherited policy while its parent is being restricted" do
    restrict_parent = -> { Forum.find(@parent.id).update!(access_mode: "staff") }
    with_uncommitted(restrict_parent) do
      assert_database_error(ActiveRecord::LockWaitTimeout) { ForumWrite.check!(@reader, @forum.id, :reply) }
    end

    assert_database_error(ActiveRecord::RecordNotFound) { ForumWrite.check!(@reader, @forum.id, :reply) }
  end

  test "a maintenance lock on memberships leaves the outer transaction usable" do
    hold = -> { Membership.with_connection { |db| db.execute("LOCK TABLE memberships IN SHARE UPDATE EXCLUSIVE MODE") } }
    with_uncommitted(hold) do |_, release|
      attempts = 0
      on_lock = lambda do |event|
        next unless event.payload[:sql].start_with?("LOCK TABLE board_settings")

        attempts += 1
        release << true if attempts == 4
      end
      ApplicationRecord.transaction do
        original = @topic.posts.count
        ActiveSupport::Notifications.subscribed(on_lock, "sql.active_record") do
          access = ForumWrite.check!(@reader, @forum.id, :reply)
          assert access.allowed?(@forum.id, :reply)
        end
        assert_operator attempts, :>=, 5
        assert_equal original, @topic.posts.count
      end
    end
  end

  test "a forum write still fails if a policy table stays busy" do
    hold = -> { ForumBan.with_connection { |db| db.execute("LOCK TABLE forum_bans IN SHARE UPDATE EXCLUSIVE MODE") } }
    with_uncommitted(hold) do
      ApplicationRecord.transaction do
        assert_raises(ActiveRecord::LockWaitTimeout) { ForumWrite.check!(@reader, @forum.id, :reply) }
        assert_equal 1, @topic.posts.count
      end
    end
  end

  test "a short maintenance lock does not lose a member's digest preference" do
    hold = -> { Alert.with_connection { |db| db.execute("LOCK TABLE alerts IN SHARE UPDATE EXCLUSIVE MODE") } }
    with_uncommitted(hold) do |_, release|
      attempts = 0
      on_lock = lambda do |event|
        next unless event.payload[:sql].start_with?("LOCK TABLE alerts IN SHARE MODE")

        attempts += 1
        release << true
      end
      ActiveSupport::Notifications.subscribed(on_lock, "sql.active_record") do
        assert AlertMail.configure(@reader, "daily")
      end
      assert_operator attempts, :>=, 2
    end
    assert_equal "daily", AlertMail.for(@reader).frequency
  end

  test "a prolonged lock never advances the cursor or prevents opting out" do
    assert AlertMail.configure(@reader, "hourly")
    saved = AlertMail.for(@reader).attributes
    hold = -> { Alert.with_connection { |db| db.execute("LOCK TABLE alerts IN SHARE UPDATE EXCLUSIVE MODE") } }
    with_uncommitted(hold) do
      assert_raises(ActiveRecord::LockWaitTimeout) { AlertMail.configure(@reader, "daily") }
      assert_equal saved, AlertMail.for(@reader).attributes
      assert AlertMail.configure(@reader, "off")
      assert_equal "off", AlertMail.for(@reader).frequency
    end
  end

  test "the digest cannot advance past an uncommitted lower alert ID" do
    assert AlertMail.configure(@reader, "hourly")
    preference = AlertMail.for(@reader)
    preference.update!(due_at: 1.minute.ago)
    delivery = AlertMail.where(id: preference.id)
    earlier = @topic.posts.first
    later = @topic.posts.create!(member: @author, body: "Second post")
    insert_earlier = -> { Alert.create!(member: @reader, post: earlier, reason: "mention") }
    last_id = nil
    with_uncommitted(insert_earlier) do |first|
      last_id = Alert.create!(member: @reader, post: later, reason: "mention").id
      assert_operator first.id, :<, last_id
      assert_equal({ skipped: 1 }, AlertDispatch.run(delivery))
      assert_nil preference.reload.batch_end
      assert_empty ActionMailer::Base.deliveries
    end

    assert_equal({ sent: 1 }, AlertDispatch.run(delivery))
    assert_equal last_id, preference.reload.through_id
    assert_includes ActionMailer::Base.deliveries.sole.body.decoded, "2 mentions"
  end

  test "an export uses the same visibility rules throughout a concurrent permission change" do
    can_read = -> { Forum.visible_to(@reader).exists?(@forum.id) }

    ApplicationRecord.uncached do
      ExportSnapshot.read do
        assert can_read.call
        Thread.new do
          ApplicationRecord.with_connection { Forum.find(@forum.id).update!(access_mode: "staff") }
        end.value
        assert can_read.call
      end
      refute can_read.call
    end
  end

  private

  def with_uncommitted(operation)
    started = Queue.new
    finish = Queue.new
    worker = Thread.new do
      ApplicationRecord.transaction do
        started << operation.call
        finish.pop
      end
    rescue StandardError => error
      started << error
      raise
    end

    result = started.pop(timeout: 5)
    flunk "Timed out waiting for the PostgreSQL write" unless result
    raise result if result.is_a?(Exception)
    yield result, finish
  ensure
    finish << true
    worker&.value
  end
end
