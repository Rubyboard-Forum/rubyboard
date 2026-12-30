require "test_helper"

class SubmissionRecoveryTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Piper")
    @forum = Category.create!(name: "Club").forums.create!(name: "Workshop")
    @topic = @forum.start_topic(@owner, "Repairs", "Show your work")
    @input = { body_title: "Paint samples", markup: "bbcode", submission_key: SecureRandom.uuid,
      body: "[b]Ultramarine[/b]\n" + ("A long line of colour. " * 92) + "\n<em>last sample</em>",
      poll_question: "Best colour?", poll_options: "Indigo\nViolet", poll_days: "7" }
    SpamSetting.current.update!(phrases: "Ultramarine")
    sign_in(@writer)
  end

  test "a held topic can be returned to the editor intact and is checked again on submission" do
    post forum_topics_path(@forum), params: @input.merge(intent: "save")
    post forum_topics_path(@forum), params: @input.merge(draft_version: Draft.sole.version)
    assert_redirected_to my_submissions_path
    review = PostReview.pending.sole
    assert_equal "phrase", review.spam_signal
    assert_empty Draft.all
    follow_redirect!
    assert_match "no-store", response.headers.fetch("Cache-Control")
    assert_select ".pending-submission strong", text: "Paint samples"
    assert_equal @input[:body], css_select(".submitted-text").first.text
    assert_select ".submitted-text em", count: 0
    assert_equal @input[:poll_options], css_select(".submitted-text")[1].text
    assert_select ".pending-submission p", text: /7 days/
    assert_select "details form[action=?]", withdraw_post_review_path(review)
    assert_select "form[action=?]", recover_post_review_path(review)
    assert_no_difference %w[Post.count Topic.count Poll.count Submission.count Alert.count] do
      patch recover_post_review_path(review), params: { body: "Substitution" }
      assert_redirected_to new_forum_topic_path(@forum)
    end
    assert_equal "withdrawn", review.reload.decision
    assert_nil review.payload
    draft = Draft.working.sole
    assert_equal @input[:body_title], draft.subject
    assert_not_equal @input[:submission_key], draft.submission_key
    %i[body markup poll_question poll_options poll_days].each { |key| assert_equal @input[key], draft[key] }
    follow_redirect!
    assert_select "input[name=body_title][value=?]", draft.subject
    assert_select "textarea[name=body]", text: draft.body
    assert_select "option[selected][value='7']"
    patch recover_post_review_path(review)
    assert_response :not_found
    post forum_topics_path(@forum), params: @input.merge(submission_key: draft.submission_key, draft_version: draft.version)
    assert_redirected_to my_submissions_path
    assert_equal "phrase", PostReview.pending.sole.spam_signal
    assert_empty Draft.all
  end

  test "a second tab saving a draft leaves both texts available" do
    post forum_topics_path(@forum), params: @input
    review = PostReview.pending.sole
    post forum_topics_path(@forum), params: { body: "My later notes", submission_key: SecureRandom.uuid, intent: "save" }
    patch recover_post_review_path(review)
    assert_redirected_to my_submissions_path
    follow_redirect!
    assert_includes response.body, "already have a draft"
    assert_select "form[action=?]", recover_post_review_path(review), count: 0
    assert_select "form[action=?]", withdraw_post_review_path(review)
    assert_equal @input[:body], PostReview.pending.sole.fields[:body]
    assert_equal "My later notes", Draft.sole.body
  end

  test "only the author can recover a reply and its original topic must still be writable" do
    BoardSetting.current.update!(review_first_post: true)
    post topic_posts_path(@topic), params: { body: "I can help", submission_key: SecureRandom.uuid }
    review = PostReview.pending.sole
    owner = open_session
    owner.sign_in(@owner)
    owner.patch recover_post_review_path(review)
    owner.assert_response :not_found
    @topic.update!(locked: true)
    get my_submissions_path
    assert_select ".pending-submission a[href=?]", topic_path(@topic), text: @topic.title
    assert_includes response.body, "This topic is locked. You can copy the full text or withdraw the submission."
    assert_select "form[action=?]", recover_post_review_path(review), count: 0
    patch recover_post_review_path(review)
    assert_redirected_to my_submissions_path
    assert_empty Draft.all
    @topic.update!(locked: false)
    get my_submissions_path
    refute_includes response.body, "This topic is locked. You can copy the full text"
    assert_select "form[action=?]", recover_post_review_path(review)
    patch recover_post_review_path(review)
    assert_redirected_to topic_path(@topic, anchor: "reply")
    assert_equal @topic, Draft.sole.destination
    assert_equal "I can help", Draft.sole.body
  end

  test "lost access still allows discarding without disclosing any text" do
    post forum_topics_path(@forum), params: @input
    review = PostReview.pending.sole
    @forum.update!(access_mode: "groups")
    patch recover_post_review_path(review)
    assert_redirected_to my_submissions_path
    follow_redirect!
    assert_select ".pending-submission", count: 0
    assert_not_includes response.body, @input[:poll_question]
    assert_not_includes response.body, @input[:body_title]
    assert_empty Draft.all
    assert_equal @input[:body], PostReview.pending.sole.fields[:body]
    patch withdraw_post_review_path(review)
    assert_nil review.reload.payload
  end

  test "read access without reply permission retains the readable title and explains unavailable recovery" do
    BoardSetting.current.update!(review_first_post: true)
    post topic_posts_path(@topic), params: { body: "My reply", markup: "plain", submission_key: SecureRandom.uuid }
    review = PostReview.pending.sole
    @forum.update!(access_mode: "public")
    @forum.forum_grants.create!(audience: "members", can_view: true, can_read: true)
    get my_submissions_path
    assert_select ".pending-submission a[href=?]", topic_path(@topic), text: @topic.title
    assert_includes response.body, "You can no longer edit a draft at this destination."
    assert_select "form[action=?]", recover_post_review_path(review), count: 0
    assert_select ".submitted-text", text: "My reply"

    @forum.update!(access_mode: "groups")
    get my_submissions_path
    assert_select ".pending-submission", count: 0
    assert_not_includes response.body, @topic.title
    assert_not_includes response.body, "My reply"
    assert_not_includes response.body, "You can no longer edit a draft at this destination."
    assert_select "details form[action=?]", withdraw_post_review_path(review)
  end

  test "Spanish plain source, locked recovery hint and draft save and clear notices are translated" do
    @writer.update!(locale: "es-ES")
    BoardSetting.current.update!(review_first_post: true)
    post topic_posts_path(@topic), params: { body: "Texto literal", markup: "plain", submission_key: SecureRandom.uuid }
    @topic.update!(locked: true)
    get my_submissions_path
    assert_select ".pending-submission summary", text: "Texto completo y formato · Texto sin formato"
    assert_select ".pending-submission a[href=?]", topic_path(@topic), text: @topic.title
    assert_includes response.body, "Este tema está cerrado. Puedes copiar el texto completo o retirar el envío."

    get new_forum_topic_path(@forum)
    assert_select "option[value=plain]", text: "Texto sin formato"
    key = SecureRandom.uuid
    post forum_topics_path(@forum), params: { body: "Otro borrador", markup: "plain", submission_key: key, intent: "save" }
    assert_redirected_to drafts_path
    assert_equal "Borrador guardado.", flash[:notice]
    post forum_topics_path(@forum), params: { body: "", submission_key: key, draft_version: Draft.sole.version, intent: "save" }
    assert_redirected_to drafts_path
    assert_equal "Borrador borrado.", flash[:notice]
    assert_empty Draft.all
  end

  test "Spanish duration and editor controls retain their original values" do
    @writer.update!(locale: "es-ES")
    post forum_topics_path(@forum), params: @input
    follow_redirect!
    assert_select ".pending-submission p", text: /7 días/
    assert_select "button", text: "Retirar y editar como borrador"
    patch recover_post_review_path(PostReview.pending.sole)
    follow_redirect!
    assert_select "option[value='1']", text: "1 día"
    assert_select "option[selected][value='7']", text: "7 días"
  end
end
