require "test_helper"

class PostEditingTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Rose")
    @other = create_member(name: "Ash")
    forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = forum.start_topic(@other, "The garden", "What grows well here?")
    @reply = @topic.posts.create!(member: @author, body: "Mint and <b>rosemary</b>")
  end

  test "an edit preserves the old text only in history and does not bump the topic" do
    sign_in(@author)
    get edit_post_path(@reply)
    assert_response :success
    assert_select "textarea[name=body]", text: @reply.body
    assert_select "input[name=revision_number][value='0']"
    bumped_at = @topic.reload.updated_at
    travel 5.minutes do
      patch post_path(@reply), params: { body: "Only mint", revision_number: 0, member_id: @other.id }
      assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{@reply.id}")
      assert_equal bumped_at, @topic.reload.updated_at
      assert_equal @author, @reply.reload.member
      assert_equal 1, @reply.revision_number
      assert_equal "Mint and <b>rosemary</b>", @reply.revisions.sole.body
      get search_path(q: "rosemary")
      assert_select "p", text: "No posts found."
      patch post_path(@reply), params: { body: "Mint and chives", revision_number: 1 }
      get history_post_path(@reply)
      assert_response :success
      assert_select ".body", count: 3
      assert_select ".body b", count: 0
      assert_includes response.body, "&lt;b&gt;rosemary&lt;/b&gt;"
      assert_equal ["Mint and chives", "Only mint", "Mint and <b>rosemary</b>"], css_select(".body").map(&:text)
    end
  end

  test "no change, invalid text and missing edit tokens cannot create revisions" do
    sign_in(@author)
    assert_no_difference "PostRevision.count" do
      patch post_path(@reply), params: { body: @reply.body, revision_number: 0 }
      assert_response :see_other
      patch post_path(@reply), params: { body: " ", revision_number: 0 }
      assert_response :unprocessable_content
      assert_select "input[name=revision_number][value='0']"
      patch post_path(@reply), params: { body: "x" * 10_001, revision_number: 0 }
      assert_response :unprocessable_content
      patch post_path(@reply), params: { body: "No revision" }
      assert_response :conflict
      assert_equal 0, @reply.reload.revision_number
    end
  end

  test "stale writes show both versions without replacing or removing the newer one" do
    sign_in(@author)
    patch post_path(@reply), params: { body: "First tab", revision_number: 0 }
    patch post_path(@reply), params: { body: "Second tab", revision_number: 0 }
    assert_response :conflict
    assert_select "textarea", text: "Second tab"
    assert_select ".body", text: "First tab"
    assert_select "input[name=revision_number][value='1']"
    delete post_path(@reply), params: { revision_number: 0 }
    assert_response :conflict
    assert_select ".body", text: "First tab"
    assert_select "input[name=revision_number][value='1']"
    assert_equal "First tab", @reply.reload.body
    assert_equal 1, @reply.revisions.count
  end

  test "guest and member access checks cover all five actions" do
    @reply.revise!(@author, "Public version", revision: 0)
    [nil, @other].each do |visitor|
      sign_in(visitor) if visitor
      get edit_post_path(@reply)
      check_denial(visitor)
      get remove_post_path(@reply)
      check_denial(visitor)
      get history_post_path(@reply)
      check_denial(visitor)
      assert_not_includes response.body, "rosemary"
      patch post_path(@reply), params: { body: "Overwrite", revision_number: 1, member_id: @author.id }
      check_denial(visitor)
      delete post_path(@reply), params: { revision_number: 1, member_id: @author.id }
      check_denial(visitor)
    end
    assert_equal "Public version", @reply.reload.body
  end

  test "an owner cannot view another author's private history or edit their post" do
    sign_in(create_member(name: "Owner", role: "owner"))
    get history_post_path(@reply)
    assert_response :forbidden
    patch post_path(@reply), params: { body: "Another member", revision_number: 0 }
    assert_response :forbidden
  end

  test "locking during editing prevents both writes and retains private history" do
    sign_in(@author)
    get edit_post_path(@reply)
    assert_response :success
    @topic.update!(locked: true)
    patch post_path(@reply), params: { body: "No", revision_number: 0 }
    assert_response :forbidden
    delete post_path(@reply), params: { revision_number: 0 }
    assert_response :forbidden
    get edit_post_path(@reply)
    assert_response :forbidden
    get remove_post_path(@reply)
    assert_response :forbidden
    get history_post_path(@reply)
    assert_response :success
    assert_equal 0, @reply.reload.revision_number
  end

  test "edit and removal deadlines run from creation, never the latest edit" do
    sign_in(@author)
    @reply.update_column(:created_at, 16.minutes.ago)
    patch post_path(@reply), params: { body: "First edit", revision_number: 0 }
    assert_response :see_other
    delete post_path(@reply), params: { revision_number: 1 }
    assert_response :forbidden
    travel 45.minutes do
      patch post_path(@reply), params: { body: "Second edit", revision_number: 1 }
      assert_response :forbidden
      get history_post_path(@reply)
      assert_response :success
      assert_equal "First edit", @reply.reload.body
    end
  end

  test "the operator can shorten one window and disable the other" do
    old_edit = ENV["RUBYBOARD_EDIT_MINUTES"]
    old_remove = ENV["RUBYBOARD_REMOVE_MINUTES"]
    ENV["RUBYBOARD_EDIT_MINUTES"] = "2"
    ENV["RUBYBOARD_REMOVE_MINUTES"] = "0"
    assert @reply.editable_by?(@author)
    assert_not @reply.removable_by?(@author)
    travel 3.minutes do
      assert_not @reply.editable_by?(@author)
    end
  ensure
    ENV["RUBYBOARD_EDIT_MINUTES"] = old_edit
    ENV["RUBYBOARD_REMOVE_MINUTES"] = old_remove
  end

  test "a separate confirmation removes the post and revisions but keeps the permalink" do
    sign_in(@author)
    @reply.revise!(@author, "Updated", revision: 0)
    get remove_post_path(@reply)
    assert_response :success
    assert_select ".body", text: "Updated"
    assert_select "input[name=revision_number][value='1']"
    assert_difference({ "Post.count" => -1, "PostRevision.count" => -1, "PostRedirect.count" => 1 }) do
      delete post_path(@reply), params: { revision_number: 1 }
    end
    assert_redirected_to topic_path(@topic)
    get post_path(@reply)
    assert_redirected_to topic_path(@topic)
    get history_post_path(@reply)
    assert_response :not_found
  end

  test "the last post cannot disappear even if another post was removed after confirmation" do
    sign_in(@author)
    get remove_post_path(@reply)
    assert_response :success
    @topic.posts.first.destroy!
    delete post_path(@reply), params: { revision_number: 0 }
    assert_response :forbidden
    assert_equal @reply, @topic.posts.reload.sole
    get edit_post_path(@reply)
    assert_select "p", text: /only post in a topic/
    assert_select "a[href=?]", remove_post_path(@reply), count: 0
  end

  private

  def check_denial(visitor)
    visitor ? assert_response(:forbidden) : assert_redirected_to(new_session_path)
  end
end
