require "test_helper"

class TopicTransfersTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Chickadee")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    @topic = @forum.start_topic(@reader, "Radio meeting", "First post")
    @other = @forum.start_topic(@owner, "Spring sale", "Tickets")
    @reply = @topic.posts.create!(member: @reader, body: "Second post")
    @final = @topic.posts.create!(member: @reader, body: "Third post")
    sign_in(@owner)
  end

  test "a move makes private posts and merged links inaccessible on the next request" do
    staff = @forum.category.forums.create!(name: "Staff", access_mode: "staff")
    visitor = open_session
    visitor.get search_path(q: "radio")
    visitor.assert_select ".row", 1
    visitor.assert_select ".row a[href=?]", post_path(@topic.posts.first)
    get new_topic_transfer_path(@topic)
    assert_select "form[action=?]", topic_transfer_path(@topic), count: 2
    transfer("move", forum_id: staff.id)
    assert_redirected_to @topic
    assert_equal staff, @topic.reload.forum
    visitor.get post_path(@reply)
    visitor.assert_response :not_found
    visitor.get search_path(q: "radio")
    visitor.assert_select ".row", 0
    assert_equal staff, ModerationEvent.sole.related_forum
    assert_equal @forum, ModerationEvent.sole.forum
  end

  test "split keeps position, stable permalinks and search without changing original followers" do
    @reader.mark_read(@topic, @reply.id)
    @reader.mark_read(@other, @other.posts.first.id)
    get search_path(q: "radio")
    get new_topic_transfer_path(@topic, post_id: @reply.id)
    assert_select "input[name=post_id][value=?]", @reply.id.to_s
    transfer("split", post_id: @reply.id, title: "Antennas")
    split = Topic.find_by!(title: "Antennas")
    assert_redirected_to split
    assert_equal [@reply.id, @final.id], split.posts.ids
    assert_nil @topic.reload.first_unread(@reader)
    assert_equal @final, split.first_unread(@reader)
    get post_path(@reply)
    assert_redirected_to topic_path(split, page: 1, anchor: "post-#{@reply.id}")
    get search_path(q: "antennas")
    assert_select ".row", 1
    assert_select ".row a[href=?]", post_path(@reply)
  end

  test "merge preserves oldest unread, private drafts, bookmarks and past links" do
    @reader.mark_read(@topic, @reply.id)
    [@topic, @other].each { |topic| TopicFollow.create!(member: @reader, topic: topic, kind: "bookmark") }
    draft = Draft.create!(member: @reader, destination: @topic, body: "A private draft", version: "v", submission_key: SecureRandom.uuid)
    original = @topic.id
    @topic.update!(view_count: 70)
    @other.update!(view_count: 40)
    transfer("merge", destination_id: @other.id)
    assert_redirected_to @other
    assert_equal 110, @other.reload.view_count
    assert_equal 4, @other.posts.count
    assert_equal "Tickets", @other.first_unread(@reader).body
    assert_equal @other, draft.reload.destination
    assert_equal "A private draft", draft.body
    assert_equal @other, TopicFollow.sole.topic
    get topic_path(original)
    assert_redirected_to @other
    get post_path(@reply)
    assert_redirected_to topic_path(@other, page: 1, anchor: "post-#{@reply.id}")
    @other.forum.update!(access_mode: "staff")
    outsider = open_session
    outsider.get topic_path(original)
    outsider.assert_response :not_found
  end

  test "stale confirmation, hidden posts and foreign scope cannot reorganise a thread" do
    outsider = open_session
    outsider.sign_in(@reader)
    outsider.post topic_transfer_path(@topic), params: { operation: "split", title: "Denied", post_id: @reply.id }
    outsider.assert_response :forbidden
    transfer("merge", destination_id: @other.id, revision: "stale")
    assert_response :unprocessable_content
    PostRemoval.change!(@reply, actor: @owner, reason: "Wrong number", revision: PostRemoval.revision(@reply), restore: false)
    transfer("merge", destination_id: @other.id)
    assert_response :unprocessable_content
    assert_equal 2, Topic.count
    assert_equal ["hide_post"], ModerationEvent.pluck(:action)
  end

  test "pins and locks record a reason even when both change at once" do
    patch topic_path(@topic), params: { title: @topic.title, locked: "1", pin_scope: "forum", reason: "Closed for repairs" }
    assert_response :see_other
    event = ModerationEvent.sole
    assert_equal @owner, event.actor
    assert_match(/Closed for repairs/, event.reason)
    assert_match(/locked=true/, event.reason)
    assert_match(/pinned=true/, event.reason)
  end

  test "a lock request without a reason cannot change the discussion" do
    patch topic_path(@topic), params: { title: @topic.title, locked: "1", pin_scope: "none" }
    assert_response :unprocessable_content
    assert_not @topic.reload.locked?
    assert_empty ModerationEvent.all
  end

  private

  def transfer(operation, **fields)
    post topic_transfer_path(@topic), params: { operation: operation, confirm: "1",
      revision: TopicTransfer.revision(@topic.reload), reason: "Keep it tidy" }.merge(fields)
  end
end
