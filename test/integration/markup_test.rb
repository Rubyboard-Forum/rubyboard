require "test_helper"

class MarkupTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Willow")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = @forum.start_topic(@author, "Woodwork", "**Unformatted** :)")
    @data = { submission_key: SecureRandom.uuid, markup: "markdown", body: "  **Oak**\r\n||walnut|| :)  " }
    sign_in(@author)
  end

  test "legacy text stays literal and a new reply starts in Markdown" do
    get topic_path(@topic)
    assert_select "article .body", text: "**Unformatted** :)"
    assert_select "article .body strong, article .smiley", 0
    assert_select "#markup option[selected][value=markdown]"
    get edit_post_path(@topic.posts.first)
    assert_select "#markup option[selected][value=plain]"
  end

  test "live and form previews have the same safe output as the published reply" do
    data = @data.merge(body: "**Oak** [bad](javascript:test) <script>x</script> :)")
    guest = open_session
    guest.post preview_path, params: data, as: :json
    guest.assert_redirected_to new_session_path
    html = nil
    assert_no_difference ["Post.count", "Submission.count", "Draft.count"] do
      post preview_path, params: data, as: :json
      assert_response :success
      assert_equal "no-store", response.headers["Cache-Control"]
      html = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html")).to_html
      post topic_posts_path(@topic), params: data.merge(intent: "preview")
      assert_select "#preview .body strong", text: "Oak"
      assert_select "#preview .body a, #preview .body script", 0
      assert_equal html, css_select("#preview .body").first.inner_html
    end
    post topic_posts_path(@topic), params: data
    follow_redirect!
    assert_equal html, css_select("article .body").last.inner_html
  end

  test "unsupported formats, oversized and malformed previews are rejected without writes" do
    assert_no_difference ["Post.count", "Draft.count", "PostRevision.count"] do
      [{ markup: "html" }, { body: "x" * 10_001 }, { body: ["x"] }, { markup: ["plain"] }].each do |change|
        post preview_path, params: @data.merge(change), as: :json
        assert_response :unprocessable_content
      end
      %w[save publish preview].each do |intent|
        post topic_posts_path(@topic), params: @data.merge(markup: "html", intent: intent)
        assert_response :unprocessable_content
      end
      patch post_path(@topic.posts.first), params: { markup: "html", body: "Bad format", revision_number: 0 }
      assert_response :unprocessable_content
    end
  end

  test "the exact source and its format follow a draft into the topic and guard against replay" do
    data = @data.merge(body_title: "A new shelf", markup: "bbcode", body: "  [b]Shelf[/b]\r\n  [code]x < y[/code]  ")
    source = data[:body].gsub("\r\n", "\n")
    post forum_topics_path(@forum), params: data.merge(intent: "save")
    draft = Draft.sole
    assert_equal ["bbcode", source], [draft.markup, draft.body]
    get new_forum_topic_path(@forum)
    assert_select "#markup option[selected][value=bbcode]"
    assert_equal source, Nokogiri::HTML5(response.body).at_css("#body").text
    data[:draft_version] = draft.version
    assert_difference "Post.count", 1 do
      post forum_topics_path(@forum), params: data
      follow_redirect!
      assert_select "article .body strong", text: "Shelf"
      assert_select "article pre code", text: "x < y"
      post forum_topics_path(@forum), params: data.merge(markup: "plain")
      assert_response :conflict
    end
    assert_equal ["bbcode", source], [Post.last.markup, Post.last.body]
    assert_empty Draft.all
  end

  test "a format-only edit preserves the imported source and prior rendering" do
    source = "[b]Birch[/b]"
    message = @forum.start_topic(@author, "Restoration", source, markup: "bbcode").posts.first
    data = { body: source, markup: "plain", revision_number: 0 }
    assert_no_difference "PostRevision.count" do
      patch post_path(message), params: data.merge(intent: "preview")
      assert_select "#preview .body", text: source
      assert_select "#preview strong:not(.preview-title)", 0
    end
    patch post_path(message), params: data
    assert_redirected_to topic_path(message.topic, page: 1, anchor: "post-#{message.id}")
    assert_equal "plain", message.reload.markup
    previous = message.revisions.sole
    assert_equal ["bbcode", source], [previous.markup, previous.body]
    get history_post_path(message)
    assert_select ".body strong", text: "Birch", count: 1
    assert_equal source, css_select(".body").first.text
  end

  test "quoted excerpts and search results omit spoiler contents" do
    post topic_posts_path(@topic), params: @data
    reply = Post.last
    assert_equal "  **Oak**\n||walnut|| :)  ", reply.body
    get topic_path(@topic, quote: reply.id)
    assert_select "article .spoiler", /walnut/
    quote = css_select("#body").first.text
    assert_includes quote, "[Spoiler]"
    assert_not_includes quote, "walnut"
    get search_path(q: "Oak")
    assert_select ".row", /Oak.*\[Spoiler\]/m
    assert_not_includes response.body, "walnut"
  end
end
