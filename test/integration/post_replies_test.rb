require "test_helper"

class PostRepliesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @author = create_member(name: "Chickadee")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    @topic = @forum.start_topic(@owner, "Radio meeting", "First post")
    @first = @topic.posts.first
    @second = @topic.posts.create!(member: @owner, body: "Second post")
    @third = @topic.posts.create!(member: @owner, body: "Third post")
    @params = { submission_key: SecureRandom.uuid, body: "Which antenna?", reply_to_id: @second.id }
  end

  test "an explicit reply survives preview, links across pages and has an idempotent receipt" do
    BoardSetting.current.update!(posts_per_page: 1)
    sign_in(@author)
    get topic_path(@topic, page: 2)
    assert_select ".reply-target[hidden] input[disabled]"
    path = topic_path(@topic, page: 2, reply_to_id: @second.id, anchor: "reply")
    assert_select "a.reply-post[href=?]", path, text: "Reply"
    assert_no_difference "Draft.count" do
      get path
      assert_select ".reply-target input[checked][value=?]", @second.id.to_s
      assert_select ".reply-target span", "In reply to #2"
      post topic_posts_path(@topic), params: @params.merge(intent: "preview")
      assert_response :success
      assert_select ".reply-target input[checked][value=?]", @second.id.to_s
    end
    assert_difference "Post.count", 1 do
      2.times do
        post topic_posts_path(@topic), params: @params
        assert_response :see_other
      end
      post topic_posts_path(@topic), params: @params.merge(reply_to_id: @first.id)
      assert_response :conflict
    end
    child = @topic.posts.last
    assert_equal @second, child.reply_to
    get topic_path(@topic, page: 4)
    assert_select ".reply-link a[href=?]", post_path(@second), text: "In reply to #2"
    get post_path(@second)
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{@second.id}")
    @author.update!(locale: "es-ES")
    BoardSetting.current.update!(posts_per_page: 4)
    get topic_path(@topic)
    assert_select ".reply-link a[href=?]", post_path(@second), text: "En respuesta al mensaje n.º 2"
    assert_select ".reply-post", text: "Responder"
    get post_path(@second)
    assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{@second.id}")
  end

  test "a quote preserves the saved reply target until the writer unchecks it" do
    sign_in(@author)
    post topic_posts_path(@topic), params: @params.merge(intent: "save")
    draft = Draft.sole
    get topic_path(@topic, quote: @first.id)
    assert_select "#body", /First post/
    assert_select ".reply-target input[checked][value='#{@params[:reply_to_id]}']"
    get topic_path(@topic, reply_to_id: @second.id)
    assert_select "#body", @params[:body]
    post topic_posts_path(@topic), params: @params.except(:reply_to_id).merge(draft_version: draft.version)
    assert_response :see_other
    assert_nil @topic.posts.last.reply_to
    assert_empty Draft.all
  end

  test "private, stale and malformed reply targets do not publish or reveal the destination" do
    private_forum = @forum.category.forums.create!(name: "Committee", access_mode: "staff")
    private_post = private_forum.start_topic(@owner, "Confidential", "Private note").posts.first
    sign_in(@author)
    @second.update!(removed_at: Time.current)
    assert_no_difference "Post.count" do
      [private_post.id, @second.id, "#{@first.id}bad", "-2", "9999999999999999999", [@first.id]].each do |id|
        get topic_path(@topic, reply_to_id: id)
        assert_response :not_found
        post topic_posts_path(@topic), params: @params.merge(reply_to_id: id)
        assert_response :unprocessable_content
        assert_select "#body", @params[:body]
        assert_select ".reply-target input[checked]", 0
        assert_not_includes response.body, private_post.body
        assert_not_includes response.body, private_post.topic.title
      end
    end
    @third.update_column(:reply_to_id, private_post.id)
    assert_empty Post.reply_links_for([@third])
    assert_nil @third.reload.reply_to
    get topic_path(@topic)
    assert_select ".reply-link", 0
    assert_not_includes response.body, post_path(private_post)
  end

  test "both directions must remain visible and in the original topic, with one query per batch" do
    @second.update!(reply_to: @first)
    @third.update!(reply_to: @second)
    posts = @topic.posts.to_a
    assert_queries_count(1) do
      assert_equal({ @second.id => @first, @third.id => @second }, Post.reply_links_for(posts))
    end
    assert_queries_match(/INNER JOIN posts AS replies/, count: 1) do
      get topic_path(@topic)
    end
    assert_select ".reply-link a", 2
    assert_select ".reply-post", 0
    @second.update!(removed_at: Time.current)
    assert_empty Post.reply_links_for(posts)
    get topic_path(@topic)
    assert_select ".reply-link", 0
    assert_not_includes response.body, post_path(@second)
    @third.update!(body: "Correction")
    @second.update!(removed_at: nil)
    @first.update!(removed_at: Time.current)
    get topic_path(@topic)
    assert_select ".reply-link a", "In reply to #1"
    assert_equal({ @third.id => @second }, Post.reply_links_for(posts))
    @second.destroy!
    assert_nil @third.reload.reply_to_id
    assert_empty Post.reply_links_for(posts)
  end

  test "nonchronological parents work but self-links, cycles and cross-topic links do not" do
    foreign = @forum.start_topic(@owner, "Other", "Foreign").posts.first
    unsaved = @topic.posts.build(member: @author, body: "Cannot parent itself")
    unsaved.reply_to = unsaved
    assert_not unsaved.valid?
    assert_not @first.update(reply_to: @first)
    assert_not @first.reload.update(reply_to: foreign)
    @first.reload.update!(reply_to: @third)
    @second.update!(reply_to: @first)
    assert_not @third.update(reply_to: @second)
    assert_not @third.reload.update(reply_to: @first)
    @first.update!(removed_at: Time.current)
    assert_not @third.reload.update(reply_to: @second)
    assert_not @third.reload.update(reply_to: @first)
    assert_raises(ActiveRecord::RecordInvalid) do
      @topic.posts.create!(member: @owner, body: "Rejected", reply_to: @first)
    end
  end

  test "a split permanently clears only branches crossing the cut, in either direction" do
    @first.update!(reply_to: @third)
    @second.update!(reply_to: @first)
    fourth = @topic.posts.create!(member: @owner, body: "Last one", reply_to: @third)
    sign_in(@owner)
    post topic_transfer_path(@topic), params: { operation: "split", title: "Antennas", post_id: @second.id,
      revision: TopicTransfer.revision(@topic.reload), reason: "Side conversation" }
    assert_response :see_other
    assert_nil @first.reload.reply_to_id
    assert_nil @second.reload.reply_to_id
    split = @second.topic
    assert_equal({ fourth.id => @third }, Post.reply_links_for(split.posts))
    private_forum = @forum.category.forums.create!(name: "Committee", access_mode: "staff")
    split.update!(forum: private_forum)
    guest = open_session
    guest.get topic_path(@topic)
    guest.assert_select ".reply-link", 0
    guest.get post_path(@third)
    guest.assert_response :not_found
  end

  test "queued replies retain one target, and approval omits a parent removed in the meantime" do
    BoardSetting.current.update!(review_first_post: true)
    [false, true].each do |removed|
      actor = create_member(name: "Contributor#{removed}")
      author = open_session
      author.sign_in(actor)
      author.post topic_posts_path(@topic), params: @params
      author.assert_redirected_to my_submissions_path
      review = PostReview.pending.sole
      assert_not review.fields.key?(:reply_to_id)
      author.post topic_posts_path(@topic), params: @params.merge(reply_to_id: @first.id)
      author.assert_response :conflict
      @second.update!(removed_at: Time.current) if removed
      review.decide!(@owner, "approved", "All good")
      published = Post.find(review.post_id)
      removed ? assert_nil(published.reply_to_id) : assert_equal(@second, published.reply_to)
    end
  end
end
