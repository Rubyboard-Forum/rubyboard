require "test_helper"

class ReplySelectionsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Dipper")
    @forum = Category.create!(name: "Club").forums.create!(name: "Meetings", access_mode: "members")
    @topic = @forum.start_topic(@reader, "Radio meeting", "Agenda")
    @replies = (2..12).to_h { |n| [n, @topic.posts.create!(member: @reader, body: "Reply number #{n}")] }
    @ids = @replies.values_at(3, 5, 12).map(&:id)
    @fields = { operation: "split", posts: @ids, title: "Antennas", reason: "A question of its own" }
    sign_in(@owner)
  end

  test "picking across pages keeps a checked reply and previews only the final selection" do
    get new_topic_reply_selection_path(@topic, post_id: @ids.last)
    assert_response :success
    assert_select "input[type=checkbox][value=?][checked]", @ids.last.to_s
    post review_topic_reply_selection_path(@topic), params: @fields.merge(page_to: "1")
    assert_response :success
    assert_select "input[name='posts[]'][value=?][type=hidden]", @ids.last.to_s
    assert_select "input[name='posts[]'][type=checkbox][checked]", count: 2
    review
    assert_select ".select-reply", count: 3
    assert_select ".selection-audience", /Guests can’t read/
    assert_select ".selection-summary", /Antennas/
    assert_no_difference "Topic.count" do
      post topic_reply_selection_path(@topic), params: @fields.merge(edit: "1", page: "2")
    end
    assert_select "input[name=title][value=Antennas]"
    assert_select "input[type=checkbox][value=?][checked]", @ids.last.to_s
  end

  test "split keeps old links, files, saves, reply trees and both reading positions" do
    @replies[3].update!(reply_to: @replies[2])
    @replies[4].update!(reply_to: @replies[3])
    @replies[5].update!(reply_to: @replies[3])
    @reader.mark_read(@topic, @replies[5].id)
    @owner.mark_read(@topic, @replies[9].id)
    saved = SavedPost.create!(member: @reader, post: @replies[5])
    file = PostAttachment.hold!(@replies[3], "Notes.txt", "a private file")
    file.update_column(:released_at, Time.current)
    PostAttachment.hold!(@replies[5], "Notes.doc", "a held file")
    @topic.update!(locked: true)
    review
    assert_select ".selection-summary", /Files: 1.*review: 1/
    commit
    split = Topic.find_by!(title: "Antennas")
    assert_redirected_to split
    assert_equal @forum, split.forum
    assert_predicate split, :locked?
    assert_equal @ids, split.posts.ids
    assert_equal @replies[6], @topic.first_unread(@reader)
    assert_equal @replies[12], split.first_unread(@reader)
    assert_equal @replies[10], @topic.first_unread(@owner)
    assert_equal @replies[12], split.first_unread(@owner)
    assert_nil @replies[3].reload.reply_to_id
    assert_nil @replies[4].reload.reply_to_id
    assert_equal @replies[3].id, @replies[5].reload.reply_to_id
    assert_equal split, saved.reload.post.topic
    get post_path(@replies[3])
    assert_redirected_to topic_path(split, page: 1, anchor: "post-#{@replies[3].id}")
    get post_attachment_path(@replies[3], file)
    assert_response :ok
    guest = open_session
    guest.get post_path(@replies[3])
    guest.assert_response :not_found
    guest.get post_attachment_path(@replies[3], file)
    guest.assert_response :not_found
    assert_equal "split_topic", ModerationEvent.sole.action
    assert_includes ModerationEvent.sole.reason, @fields[:reason]
  end

  test "actor, selected posts, reason, title, action and expiry are all bound to a single review" do
    review
    other = open_session
    other.sign_in(create_member(name: "SecondHost", role: "owner"))
    other.post topic_reply_selection_path(@topic), params: @fields.merge(confirmation: @token)
    other.assert_response :unprocessable_content
    assert_no_difference ["Topic.count", "ModerationEvent.count"] do
      [{ posts: @ids.drop(1) }, { title: "Swapped" }, { reason: "Swapped" }, { operation: "hide" }].each do |change|
        commit(change)
        assert_response :unprocessable_content
      end
      travel 16.minutes do
        commit
        assert_response :unprocessable_content
      end
    end
  end

  test "a reply removed on another page drops out of the picker after a stale review" do
    review
    hidden = @replies[12]
    PostRemoval.change!(hidden, actor: @owner, reason: "Duplicate", revision: PostRemoval.revision(hidden), restore: false)
    assert_no_difference "Topic.count" do
      commit
    end
    assert_response :unprocessable_content
    assert_select "input[name='posts[]'][value=?]", hidden.id.to_s, count: 0
    assert_select "input[type=checkbox][checked]", count: 2
    assert_select "input[name=title][value=Antennas]"
    assert_select "input[name=confirmation]", 0
  end

  test "a change to visibility, a file or a reply needs another preview" do
    review
    @forum.update!(access_mode: "public")
    commit
    assert_response :unprocessable_content
    review
    assert_select ".selection-audience", /Guests can read/
    PostAttachment.hold!(@replies[3], "Notes.pdf", "new file")
    commit
    assert_response :unprocessable_content
    review
    @replies[5].update!(body: "An edited answer")
    commit
    assert_response :unprocessable_content
    assert_empty ModerationEvent.all
  end

  test "hiding leaves the original intact and records a separate reversible decision for each reply" do
    @fields[:operation] = "hide"
    review
    assert_difference "ModerationEvent.count", 3 do
      commit
    end
    assert_redirected_to @topic
    assert_equal @ids, Post.removed.order(:id).ids
    assert_equal 9, @topic.posts.count
    hidden = Post.removed.find(@ids.last)
    PostRemoval.change!(hidden, actor: @owner, reason: "On topic", revision: PostRemoval.revision(hidden), restore: true)
    assert_equal @ids.first(2), Post.removed.order(:id).ids
  end

  test "members, openers and replies from another topic cannot be included" do
    session = open_session
    session.sign_in(@reader)
    session.get new_topic_reply_selection_path(@topic)
    session.assert_response :forbidden
    session.post review_topic_reply_selection_path(@topic), params: @fields
    session.assert_response :forbidden
    another = @forum.start_topic(@owner, "Elsewhere", "A different post")
    [[@topic.posts.first.id], [], [another.posts.first.id], (1..51).to_a, ["12x"]].each do |ids|
      post review_topic_reply_selection_path(@topic), params: @fields.merge(posts: ids)
      assert_response :unprocessable_content
      assert_select "input[name=confirmation]", 0
    end
    assert_empty ModerationEvent.all
  end

  private

  def review
    post review_topic_reply_selection_path(@topic), params: @fields
    assert_response :success
    @token = css_select("input[name=confirmation]").first["value"]
  end

  def commit(change = {})
    post topic_reply_selection_path(@topic), params: @fields.merge(confirmation: @token).merge(change)
  end
end
