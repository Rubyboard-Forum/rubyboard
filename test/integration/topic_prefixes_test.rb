require "test_helper"

class TopicPrefixesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @seller = create_member(name: "Dipper")
    @reader = create_member(name: "Kestrel")
    @forum = Category.create!(name: "Club").forums.create!(name: "Sale")
    @other = @forum.category.forums.create!(name: "Members", access_mode: "members")
    @wanted = @forum.topic_prefixes.create!(name: "Wanted", tone: "amber")
    @sold = @forum.topic_prefixes.create!(name: "Sold", tone: "green")
    @verified = @forum.topic_prefixes.create!(name: "Verified", staff_only: true)
    @fields = { body_title: "Portable radio", body: "Which aerial?", topic_prefix_id: @wanted.id,
      submission_key: SecureRandom.uuid, markup: "plain" }
  end

  test "an owner can create, sort, retire and restore a prefix without changing topic titles" do
    sign_in(@owner)
    get edit_forum_path(@forum)
    assert_select "a[href=?]", forum_topic_prefixes_path(@forum)
    get forum_topic_prefixes_path(@forum)
    assert_response :ok
    assert_select "form[action=?]", forum_topic_prefixes_path(@forum)
    post forum_topic_prefixes_path(@forum), params: { topic_prefix: { name: "Loan", tone: "blue", position: 1 } }
    assert_redirected_to forum_topic_prefixes_path(@forum)
    loan = @forum.topic_prefixes.listed.first
    assert_equal "Loan", loan.name
    topic = @forum.start_topic(@seller, "Loan please", "A meter")
    TopicLabel.create!(topic: topic, topic_prefix: loan)

    patch forum_topic_prefix_path(@forum, loan), params: { topic_prefix: { lock_version: 0, retired: "1" } }
    assert_predicate loan.reload, :retired?
    get new_forum_topic_path(@forum)
    assert_select "select[name=topic_prefix_id] option[value=?]", loan.id.to_s, count: 0
    get forum_path(@forum, prefix: loan.id)
    assert_select ".topic-list .topic-prefix", text: "Loan"
    assert_equal "Loan please", topic.reload.title
    patch forum_topic_prefix_path(@forum, loan), params: { topic_prefix: { lock_version: 0, retired: "0" } }
    assert_predicate loan.reload, :retired?
    patch forum_topic_prefix_path(@forum, loan), params: { topic_prefix: { lock_version: loan.lock_version, retired: "0" } }
    assert_not loan.reload.retired?

    [[@wanted.name.downcase, "red"], ["Other", "anything"], ["<html>", "red"]].each do |name, tone|
      post forum_topic_prefixes_path(@forum), params: { topic_prefix: { name: name, tone: tone } }
      assert_response :unprocessable_content
    end
  end

  test "a seller can resume a draft, publish, filter and change their own label" do
    sign_in(@seller)
    get new_forum_topic_path(@forum)
    assert_select "select[name=topic_prefix_id] option", count: 3
    assert_select "select[name=topic_prefix_id] option[value=?]", @verified.id.to_s, count: 0
    post forum_topics_path(@forum), params: @fields.merge(intent: "save"), as: :json
    assert_response :success
    @fields[:draft_version] = response.parsed_body.fetch("version")
    get new_forum_topic_path(@forum)
    assert_select "select[name=topic_prefix_id] option[selected][value=?]", @wanted.id.to_s
    post forum_topics_path(@forum), params: @fields
    topic = @forum.topics.sole
    assert_redirected_to topic
    get topic_path(topic)
    assert_select "h1 .topic-prefix", "Wanted"
    assert_select ".topic-options a[href=?]", edit_topic_label_path(topic)
    get edit_topic_label_path(topic)
    assert_response :success
    original = TopicLabel.sole.id
    patch topic_label_path(topic), params: { previous: original, prefix: @sold.id }
    assert_redirected_to topic
    get forum_path(@forum, prefix: @sold.id)
    assert_select ".topic-list .topic-prefix.prefix-green", text: "Sold"
    get forum_path(@forum, prefix: @wanted.id)
    assert_select ".topic-list .subject", count: 0
    patch topic_label_path(topic), params: { previous: original, prefix: "" }
    assert_redirected_to edit_topic_label_path(topic)
    patch topic_label_path(topic), params: { previous: TopicLabel.sole.id, prefix: "" }
    assert_redirected_to topic
    assert_empty TopicLabel.all
  end

  test "a staff-only prefix resists forged publication, relabelling and unauthorised removal" do
    foreign = @other.topic_prefixes.create!(name: "Secret")
    sign_in(@seller)
    get forum_topic_prefixes_path(@forum)
    assert_response :forbidden
    get forum_path(@forum, prefix: foreign.id)
    assert_response :not_found
    [@verified.id, foreign.id, "bad"].each do |id|
      post forum_topics_path(@forum), params: @fields.merge(topic_prefix_id: id)
      assert_response :unprocessable_content
    end
    assert_empty @forum.topics
    topic = @forum.start_topic(@seller, "Question", "Can I list it?")
    patch topic_label_path(topic), params: { prefix: @verified.id }
    assert_response :unprocessable_content
    moderator = open_session
    moderator.sign_in(@owner)
    moderator.patch topic_label_path(topic), params: { prefix: @verified.id }
    moderator.assert_redirected_to topic
    get edit_topic_label_path(topic)
    assert_response :forbidden
    patch topic_label_path(topic), params: { previous: TopicLabel.sole.id, prefix: "" }
    assert_response :forbidden
    assert_equal @verified, TopicLabel.sole.topic_prefix
    assert_equal "change_topic", ModerationEvent.sole.action
    topic.update!(forum: @other)
    assert_empty TopicLabel.all
  end

  test "a different author cannot change a prefix, even if the opening post was hidden" do
    topic = @forum.start_topic(@seller, "Help", "Which aerial?")
    topic.posts.create!(member: @reader, body: "One with a lead")
    opener = topic.posts.first
    PostRemoval.change!(opener, actor: @owner, reason: "Check", revision: PostRemoval.revision(opener), restore: false)
    sign_in(@reader)
    patch topic_label_path(topic), params: { prefix: @sold.id }
    assert_response :forbidden
    assert_empty TopicLabel.all
  end

  test "queued topics preserve the label and approval rechecks its availability" do
    BoardSetting.current.update!(review_first_post: true)
    sign_in(@seller)
    post forum_topics_path(@forum), params: @fields
    review = PostReview.sole
    assert_equal @wanted.id.to_s, review.fields[:topic_prefix_id]
    @wanted.update!(staff_only: true)
    assert_raises(PostingPolicy::Blocked) { review.decide!(@owner, "approved", "Fine") }
    assert_empty @forum.topics
    @wanted.update!(staff_only: false)
    review.reload.decide!(@owner, "approved", "Fine")
    assert_equal @wanted, TopicLabel.sole.topic_prefix
    assert_equal @fields[:body_title], TopicLabel.sole.topic.title
  end
end
