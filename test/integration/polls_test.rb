require "test_helper"

class PollsTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Moss")
    @reader = create_member(name: "Aster")
    @forum = Category.create!(name: "Club").forums.create!(name: "Talk")
    @data = { submission_key: SecureRandom.uuid, body_title: "Next meetup", body: "Which day is best?",
      poll_question: "Weekend?", poll_options: "Saturday\r\n Sunday  ", poll_days: "1" }
    sign_in(@author)
  end

  test "an incomplete poll can be the whole private draft and survives preview" do
    get new_forum_topic_path(@forum)
    assert_select ".poll-fields:not([open])"
    data = @data.merge(body_title: "", body: "", poll_options: "Saturday")
    post forum_topics_path(@forum), params: data.merge(intent: "save"), as: :json
    assert_response :success
    draft = Draft.sole
    assert_not_includes draft.poll_question_before_type_cast, "Weekend?"
    assert_not_includes draft.poll_options_before_type_cast, "Saturday"
    get new_forum_topic_path(@forum)
    assert_select ".poll-fields[open] input[value='Weekend?']"
    assert_select "textarea[name=poll_options]", text: "Saturday"
    assert_select "option[value='1'][selected]"
    guest = open_session
    guest.sign_in(@reader)
    guest.get new_forum_topic_path(@forum)
    assert_not_includes guest.response.body, "Saturday"
    data = @data.merge(draft_version: draft.version)
    post forum_topics_path(@forum), params: data.merge(intent: "preview")
    assert_select "textarea[name=poll_options]", text: /Saturday/
    assert_empty Poll.all
    post forum_topics_path(@forum), params: data
    assert_redirected_to Topic.sole
    assert_empty Draft.all
    assert_equal %w[Saturday Sunday], Poll.sole.options
  end

  test "a repeated publish cannot duplicate or replace the poll" do
    publish
    post forum_topics_path(@forum), params: @data
    assert_redirected_to @topic
    post forum_topics_path(@forum), params: @data.merge(poll_days: "7")
    assert_response :conflict
    assert_equal 1, Poll.sole.days
    post topic_posts_path(@topic), params: @data.merge(submission_key: SecureRandom.uuid)
    assert_response :see_other
    assert_equal 1, Poll.count
  end

  test "invalid polls roll back topic, post and receipt and retain the saved draft" do
    post forum_topics_path(@forum), params: @data.merge(intent: "save")
    data = @data.merge(draft_version: Draft.sole.version)
    assert_no_difference ["Poll.count", "Submission.count", "Topic.count", "Post.count", "Draft.count"] do
      [{ poll_options: "Only one" }, { poll_options: "Sunday\n  SUNDAY " }, { poll_question: "" },
       { poll_options: (1..11).to_a.join("\n") }, { poll_options: "Short\n" + "x" * 101 },
       { poll_days: "1xyz" }, { poll_days: "-1" }].each do |bad|
        post forum_topics_path(@forum), params: data.merge(bad)
        assert_response :unprocessable_content
        assert_select ".poll-fields[open]"
      end
    end
  end

  test "guests can read escaped results, but cannot vote or close" do
    publish(poll_question: "<b>Weekend?</b>", poll_options: "<script>day</script>\nSunday")
    guest = open_session
    guest.get topic_path(@topic)
    guest.assert_select "#poll h2", text: "<b>Weekend?</b>"
    guest.assert_select "#poll script, #poll input[type=radio]", 0
    guest.assert_select "#poll a", text: "Sign in to vote"
    guest.post poll_votes_path(@topic), params: { choice: 1 }
    guest.assert_redirected_to new_session_path
    guest.post close_poll_path(@topic)
    guest.assert_redirected_to new_session_path
    assert_empty PollVote.all
    assert_not @poll.reload.closed?
  end

  test "a signed-in member gets one final vote and may only pick a listed choice" do
    publish
    ["0", "3", "2abc", "-1", "", ["1", "2"]].each do |bad|
      post poll_votes_path(@topic), params: { choice: bad }
      assert_empty PollVote.all
    end
    post poll_votes_path(@topic), params: { choice: 1, member_id: @reader.id }
    assert_redirected_to topic_path(@topic, anchor: "poll")
    follow_redirect!
    assert_select "#poll strong", text: "(Your vote)"
    assert_select "#poll input[type=radio]", 0
    post poll_votes_path(@topic), params: { choice: 2 }
    assert_redirected_to topic_path(@topic, anchor: "poll")
    assert_equal [@author, 1], [PollVote.sole.member, PollVote.sole.choice]
    second = open_session
    second.sign_in(@reader)
    second.get topic_path(@topic)
    second.assert_select "#poll input[type=radio]", 2
    second.post poll_votes_path(@topic), params: { choice: 2 }
    assert_equal({ 1 => 1, 2 => 1 }, @poll.votes.group(:choice).count)
  end

  test "the deadline closes voting even if the topic is unlocked" do
    publish
    @topic.update!(locked: true)
    post poll_votes_path(@topic), params: { choice: 1 }
    assert_empty PollVote.all
    get topic_path(@topic)
    assert_select "#poll input[type=radio]", 0
    @topic.update!(locked: false)
    get topic_path(@topic)
    assert_select "#poll input[type=radio]", 2
    travel_to @poll.deadline + 1.second do
      post poll_votes_path(@topic), params: { choice: 1 }
      assert_empty PollVote.all
      follow_redirect!
      assert_select "#poll input[type=radio]", 0
      assert_includes response.body, "Poll closed"
    end
  end

  test "a suspended author loses voting and closing rights on an existing session" do
    publish
    @author.update!(suspended_at: Time.current)
    post poll_votes_path(@topic), params: { choice: 1 }
    assert_redirected_to new_session_path
    post close_poll_path(@topic)
    assert_redirected_to new_session_path
    assert_empty PollVote.all
    assert_not @poll.reload.closed?
  end

  test "only the author or staff can close a poll early and closing is final" do
    publish(poll_days: "")
    assert_nil @poll.deadline
    other = open_session
    other.sign_in(@reader)
    other.post close_poll_path(@topic), params: { member_id: @author.id }
    other.assert_response :forbidden
    assert_not @poll.reload.closed?
    post close_poll_path(@topic)
    assert @poll.reload.closed?
    post poll_votes_path(@topic), params: { choice: 1 }
    assert_empty PollVote.all
    post close_poll_path(@topic)
    assert_response :forbidden
    staff = open_session
    staff.sign_in(create_member(name: "Owner", role: "owner"))
    publish(submission_key: SecureRandom.uuid)
    staff.post close_poll_path(@topic)
    assert @poll.reload.closed?
  end

  test "the endpoint cannot be used to add a poll to an existing discussion" do
    topic = @forum.start_topic(@author, "Just talk", "No votes here")
    post poll_votes_path(topic), params: { choice: 1 }
    assert_response :not_found
    post close_poll_path(topic)
    assert_response :not_found
    assert_empty Poll.all
  end

  private

  def publish(**changes)
    post forum_topics_path(@forum), params: @data.merge(changes)
    assert_response :see_other
    @poll = Poll.last
    @topic = @poll.topic
  end
end
