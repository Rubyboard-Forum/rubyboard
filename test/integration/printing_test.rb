require "test_helper"

class PrintingTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Maple")
    @reader = create_member(name: "Finch", time_zone: "Madrid", locale: "en-GB", theme: "midnight")
    @forum = Category.create!(name: "Club").forums.create!(name: "Ramblers")
    @topic = @forum.start_topic(@author, "Walks", "Walking by the sea")
    @first = @topic.posts.first
  end

  test "page jumps are bounded GET forms on topics and topic lists without quote parameters" do
    get topic_path(@topic)
    assert_select ".page-jump", 0
    assert_select ".print-link[href=?]", print_topic_path(@topic)
    @topic.posts.create!(member: @author, body: "A reply")
    other = @forum.start_topic(@author, "More walks", "The river")
    BoardSetting.current.update!(topics_per_page: 1, posts_per_page: 1)
    sign_in(@reader)
    [@topic, other].each do |topic|
      %w[bookmark subscription].each { |kind| TopicFollow.create!(member: @reader, topic: topic, kind: kind) }
    end
    [forum_path(@forum), new_posts_path, bookmarks_path, subscriptions_path, topic_path(@topic)].each do |url|
      get url, params: { page: 2, quote: @first.id }
      assert_response :success
      assert_select "a[rel=prev][href=?]", "#{url}?page=1"
      assert_select "form.page-jump[action=?][method=get]", url do
        assert_select "label[for=jump-page]", "Jump to page"
        assert_select "input#jump-page[type=number][min='1'][max='2'][name=page][value='2'][required]"
        assert_select "input[name=quote]", 0
      end
    end
  end

  test "print is read only, uses the reader's format and excludes private controls and drafts" do
    post = @topic.posts.create!(member: @author, body: "@Finch **A note** <script>bad()</script>", markup: "markdown")
    post.update!(created_at: Time.utc(2026, 12, 18, 19, 30))
    Draft.create!(member: @reader, destination: @topic, body: "private draft", version: "v", submission_key: SecureRandom.uuid)
    poll = Poll.create!(topic: @topic, member: @author, question: "Sunday?", options: %w[Yes No])
    poll.votes.create!(member: @reader, choice: 1)
    sign_in(@reader)
    assert_equal 1, Alert.visible_to(@reader).unread.count
    assert_no_difference ["ReadMark.count", "Alert.unread.count", "Post.count", "PollVote.count"] do
      get print_topic_path(@topic)
      assert_response :success
    end
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_select "html[lang=en-GB][data-theme=midnight]"
    assert_select "button[data-print]", "Print topic"
    assert_select ".print-thread h1", "Walks"
    assert_select ".print-thread article", 2
    assert_select "article#post-#{post.id} time", "18 Dec 2026 at 20:30"
    assert_select "article a[href=?]", post_path(post), text: "#2"
    assert_select ".body strong", "A note"
    assert_select ".print-poll li", "Yes · 1 vote"
    assert_select "form, .body script, .account, .post-actions, [data-activity]", 0
    assert_not_includes response.body, "private draft"
    assert_not_includes response.body, "Your vote"
    assert_not_includes response.body, @reader.email
  end

  test "long print sections follow current page, preserve numbers and refuse unbounded sizes" do
    51.times { |i| @topic.posts.create!(member: @author, body: "Entry #{i + 2}") }
    get topic_path(@topic, page: 6)
    assert_select ".print-link[href=?]", print_topic_path(@topic, page: 2)
    get print_topic_path(@topic, page: -1, photos: 1, per_page: 500)
    assert_select "article", 50
    assert_select "h2 a", "#50"
    assert_select "a[rel=next][href=?]", print_topic_path(@topic, page: 2, photos: 1)
    assert_select ".page-jump input[name=photos][value='1']"
    get print_topic_path(@topic, page: 9999)
    assert_select "article", 2
    assert_select ".print-title a[href='#jump-page']", "Section 2 of 2"
    assert_select ".print-title p", /Section 2 of 2 · Posts 51–52 of 52/
    assert_select "article h2 a[href=?]", post_path(@topic.posts.last), text: "#52"
    assert_select ".page-jump input[max='2'][value='2']"
    assert_select "button[data-print]", "Print this section"
  end

  test "photos are opt-in, hidden posts and revoked attachments stay private" do
    image = PostImage.create!(post: @first, member: @author, alt_text: "Old pier", jpeg: "test".b)
    url = post_image_path(@first, image)
    get print_topic_path(@topic)
    assert_select "figure a[href=?]", url, text: /Old pier/
    assert_select "figure img", 0
    get print_topic_path(@topic, photos: 1)
    assert_select "figure img[src=?][alt=?]", url, image.alt_text
    @topic.posts.create!(member: @author, body: "Visible")
    @first.update_column(:removed_at, Time.current)
    get print_topic_path(@topic, photos: 1)
    assert_select "article", 1
    assert_not_includes response.body, "Old pier"
    assert_not_includes response.body, "Walking by the sea"
    get url
    assert_response :not_found
    @topic.posts.last.update_column(:removed_at, Time.current)
    get print_topic_path(@topic)
    assert_response :not_found
  end

  test "merged links recheck current forum access before redirecting or rendering" do
    redirect = TopicRedirect.create!(old_id: 9999, topic: @topic)
    @forum.update!(access_mode: "members")
    [@topic.id, redirect.old_id].each do |id|
      get print_topic_path(id)
      assert_response :not_found
      assert_not_includes response.body, @topic.title
    end
    sign_in(@reader)
    get print_topic_path(redirect.old_id)
    assert_redirected_to print_topic_path(@topic)
    follow_redirect!
    assert_select "article", 1
    @forum.update!(access_mode: "staff")
    get print_topic_path(@topic)
    assert_response :not_found
    assert_not_includes response.body, "Walking by the sea"
  end

  test "the screen preview follows the active theme and empty printouts stay readable" do
    BoardExtension.install!(BoardExtension.sample("dial-up")).switch!(true)
    @first.destroy!
    get print_topic_path(@topic)
    assert_response :success
    assert_select "html[data-skin=bevel]"
    assert_select "article", 0
    assert_select ".print-thread .pad", "No posts remain in this topic."
  end
end
