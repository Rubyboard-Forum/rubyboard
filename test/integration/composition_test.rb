require "test_helper"

class CompositionTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Aster")
    @other = create_member(name: "Fern")
    @forum = Category.create!(name: "Club").forums.create!(name: "Talk")
    @topic = @forum.start_topic(@other, "The allotment", "What grows here?")
    @data = { submission_key: SecureRandom.uuid, body: "A private basil note" }
    sign_in(@author)
  end

  test "only the draft author can read, replace or discard saved text" do
    post topic_posts_path(@topic), params: @data.merge(intent: "save", member_id: @other.id), as: :json
    assert_response :success
    draft = Draft.sole
    assert_equal @author, draft.member
    assert_equal draft.version, response.parsed_body.fetch("version")
    assert_not_includes draft.body_before_type_cast, @data[:body]
    get drafts_path
    assert_includes response.body, @data[:body]
    assert_equal "no-store", response.headers["Cache-Control"]
    get topic_path(@topic)
    assert_select "#body", text: @data[:body]
    assert_select "input[name=draft_version][value=?]", draft.version
    get search_path(q: "basil")
    assert_select ".row", 0
    guest = open_session
    guest.get drafts_path
    guest.assert_redirected_to new_session_path
    guest.post topic_posts_path(@topic), params: @data.merge(intent: "save")
    guest.assert_redirected_to new_session_path
    owner = open_session
    owner.sign_in(create_member(name: "Owner", role: "owner"))
    owner.get drafts_path
    owner.assert_select ".row", 0
    owner.get topic_path(@topic)
    assert_not_includes owner.response.body, @data[:body]
    owner.delete draft_path(draft), params: { draft_version: draft.version }
    owner.assert_response :not_found
    delete draft_path(draft), params: { draft_version: "old" }
    assert_equal draft, Draft.sole
    delete draft_path(draft), params: { draft_version: draft.version }
    assert_empty Draft.all
  end

  test "new topic and reply drafts have different destinations, clear on publish and cannot be replayed" do
    assert_no_difference ["Post.count", "Topic.count"] do
      post forum_topics_path(@forum), params: @data.merge(intent: "save", body_title: "My private subject")
      assert_redirected_to drafts_path
      get new_forum_topic_path(@forum)
      assert_select "input#title[value='My private subject']"
      assert_select "input[name=submission_key][value=?]", @data[:submission_key]
      post topic_posts_path(@topic), params: @data.merge(intent: "save", submission_key: SecureRandom.uuid)
    end
    saved = Draft.find_by!(destination: @forum)
    assert_not_includes saved.subject_before_type_cast, "My private subject"
    data = @data.merge(body_title: "My public subject", draft_version: saved.version)
    assert_difference({ "Topic.count" => 1, "Post.count" => 1, "Draft.count" => -1 }) do
      2.times do
        post forum_topics_path(@forum), params: data
        assert_redirected_to Topic.last
      end
    end
    assert_equal @topic, Draft.sole.destination
    post forum_topics_path(@forum), params: data.merge(intent: "save"), as: :json
    assert_response :conflict
    assert_equal 1, Draft.count
    post forum_topics_path(@forum), params: data.merge(body: "Unrelated content")
    assert_response :conflict
    assert_select "#body", text: "Unrelated content"
  end

  test "a stale tab cannot overwrite or publish a newer draft" do
    post topic_posts_path(@topic), params: @data.merge(intent: "save"), as: :json
    version = response.parsed_body.fetch("version")
    data = @data.merge(draft_version: version, intent: "save")
    post topic_posts_path(@topic), params: data.merge(body: "From another device"), as: :json
    assert_response :success
    post topic_posts_path(@topic), params: data, as: :json
    assert_response :conflict
    assert_no_difference "Post.count" do
      post topic_posts_path(@topic), params: data.merge(intent: "publish")
      assert_response :conflict
      assert_select "#body", text: @data[:body]
    end
    assert_equal "From another device", Draft.sole.body
  end

  test "server preview escapes markup, carries the same key and never publishes" do
    assert_no_difference ["Draft.count", "Post.count", "Submission.count", "Topic.count"] do
      [forum_topics_path(@forum), topic_posts_path(@topic)].each do |url|
        post url, params: @data.merge(intent: "preview", body_title: "<b>Subject</b>", body: "> A quote\n<script>alert(1)</script>")
        assert_response :success
        assert_select "#preview blockquote", text: "A quote"
        assert_select "#preview script, #preview b", 0
        assert_includes response.body, "&lt;script&gt;"
        assert_select "input[name=submission_key][value=?]", @data[:submission_key]
      end
    end
  end

  test "quotes append to existing work and do not write on GET" do
    post topic_posts_path(@topic), params: @data.merge(intent: "save")
    get topic_path(@topic, quote: @topic.posts.first.id)
    assert_select "textarea", /private basil note.*Fern wrote:.*What grows here/m
    assert_equal @data[:body], Draft.sole.body
  end

  test "a lock after composition preserves a private copy and rejects the post" do
    staff = open_session
    staff.sign_in(create_member(name: "Owner", role: "owner"))
    staff.patch topic_path(@topic), params: { title: @topic.title, reason: "Update topic placement and replies", pin_scope: "none", locked: "1" }
    assert @topic.reload.locked?
    assert_no_difference "Post.count" do
      post topic_posts_path(@topic), params: @data
      assert_redirected_to @topic
      follow_redirect!
      assert_select "a[href=?]", drafts_path, text: "View your saved draft"
      assert_select "form#composer", 0
    end
    assert_equal @data[:body], Draft.sole.body
    staff.get drafts_path
    assert_not_includes staff.response.body, @data[:body]
    staff.patch topic_path(@topic), params: { title: @topic.title, reason: "Update topic placement and replies", pin_scope: "none", locked: "0" }
    get topic_path(@topic)
    assert_select "#body", text: @data[:body]
    post topic_posts_path(@topic), params: @data.merge(draft_version: Draft.sole.version)
    assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{Post.last.id}")
    assert_empty Draft.all
  end

  test "invalid submissions never clear a draft and published keys do not recreate removed posts" do
    post topic_posts_path(@topic), params: @data.merge(intent: "save")
    saved = Draft.sole
    data = @data.merge(draft_version: saved.version)
    post topic_posts_path(@topic), params: data.merge(body: " ")
    assert_response 422
    assert_equal saved.body, Draft.sole.body
    post topic_posts_path(@topic), params: data
    reply = Post.last
    delete post_path(reply), params: { revision_number: 0 }
    assert_no_difference "Post.count" do
      post topic_posts_path(@topic), params: data
      assert_response :conflict
    end
  end
end
