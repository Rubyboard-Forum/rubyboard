require "test_helper"

class SubmissionFeedbackTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Weaver")
    @forum = Category.create!(name: "Crafts").forums.create!(name: "Workshops")
    @topic = @forum.start_topic(@author, "Patterns", "A knot")
    @post = @topic.posts.first
    sign_in(@author)
  end

  test "a rejected edit focuses the explanation and leaves the submitted source available" do
    get edit_post_path(@post)
    assert_select "[autofocus]", count: 0

    patch post_path(@post), params: { body: "   ", markup: "plain", revision_number: @post.revision_number }
    assert_feedback :unprocessable_content
    assert_select "form#composer textarea#body", count: 1
    assert_equal "A knot", @post.reload.body
  end

  test "a revision conflict gives the reader a single place to start comparing" do
    patch post_path(@post), params: { body: "My version", markup: "plain", revision_number: @post.revision_number + 1 }
    assert_feedback :conflict
    assert_select "textarea#body", text: "My version"
    assert_includes response.body, "A knot"
  end

  test "a rejected report focuses the explanation while a successful preview leaves focus alone" do
    post topic_posts_path(@topic), params: { body: "Preview of the reply", intent: "preview", submission_key: SecureRandom.uuid }
    assert_response :success
    assert_select "[autofocus]", count: 0

    other = create_member(name: "Reader")
    post_to_report = @forum.start_topic(other, "Fabric", "A piece of linen").posts.first
    post post_reports_path(post_to_report), params: { category: "other", report_details: " ", post_revision: post_to_report.revision_number }
    assert_feedback :unprocessable_content
  end

  private

  def assert_feedback(status)
    assert_response status
    assert_select "[autofocus]", count: 1
    assert_select "#submission-error[role=alert][tabindex='-1'][autofocus]", text: /\S/
  end
end
