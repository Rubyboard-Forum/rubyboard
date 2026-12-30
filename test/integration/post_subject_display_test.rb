require "test_helper"

class PostSubjectDisplayTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Maple")
    @forum = Category.create!(name: "Club").forums.create!(name: "Walks")
    @topic = @forum.start_topic(@author, "Weekend walk", "What time shall we meet?")
    @first = @topic.posts.first
  end

  test "only distinct subjects appear as plain text above the reply on screen and in print" do
    @first.update!(subject: @topic.title)
    [nil, "", "   ", " #{@topic.title} "].each { |value| reply(value) }
    subject = "Re: <b>Saturday</b> & [i]Sunday[/i] **morning**"
    post = reply(subject)
    long = reply("Ñ" * 255)
    each_view do
      assert_select ".post-subject", count: 2
      assert_select "#post-#{post.id} .post-subject[dir=auto]", text: subject
      assert_select "#post-#{post.id} .post-subject + .body", text: post.body
      assert_select "#post-#{long.id} .post-subject", text: long.subject
      assert_select ".post-subject *", count: 0
    end
    @topic.update!(title: "Walks this month")
    each_view { assert_select "#post-#{@first.id} .post-subject", text: "Weekend walk" }
  end

  test "removed and restricted posts disclose no subjects on screen or in print" do
    @first.update!(subject: "Meet at the bridge")
    removed = reply("Meet at the station")
    removed.update_column(:removed_at, Time.current)
    each_view do
      assert_select ".post-subject", text: @first.subject
      refute_includes response.body, removed.subject
    end
    @forum.update!(access_mode: "staff")
    [topic_path(@topic), print_topic_path(@topic)].each do |url|
      get url
      assert_response :not_found
      refute_includes response.body, @first.subject
      refute_includes response.body, removed.subject
    end
  end

  test "a collapsed post hides the subject until the reader shows that post" do
    reader = create_member(name: "Fern")
    MemberIgnore.create!(member: reader, ignored: @author)
    @first.update!(subject: "Take the path by the river")
    other = reply("Bring a raincoat")
    sign_in reader
    get topic_path(@topic)
    assert_select ".ignored-post", count: 2
    refute_includes response.body, @first.subject
    refute_includes response.body, other.subject
    get topic_path(@topic, show_post: other.id)
    assert_select ".post-subject", text: other.subject, count: 1
    refute_includes response.body, @first.subject
    assert_select "input[name*=subject]", count: 0
  end

  test "the heading uses the loaded topic and tolerates a post without a subject column" do
    post = Post.find(reply("What to bring").id)
    old = Post.select(:id, :topic_id, :body).find(@first.id)
    helper = ApplicationController.helpers
    assert_no_queries do
      assert_nil helper.post_subject(old, @topic)
      assert_includes helper.post_subject(post, @topic), "What to bring"
    end
  end

  private

  def reply(subject)
    @topic.posts.create!(member: @author, subject: subject, body: "Nine would work for me.")
  end

  def each_view
    [topic_path(@topic), print_topic_path(@topic)].each do |url|
      get url
      assert_response :success
      yield
    end
  end
end
