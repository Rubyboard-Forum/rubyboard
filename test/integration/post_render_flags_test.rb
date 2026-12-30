require "test_helper"

class PostRenderFlagsIntegrationTest < ActionDispatch::IntegrationTest
  VIDEO = "https://www.youtube.com/watch?v=AbC_xYz-123"
  EXPLICIT = "https://example.test/intentional"

  setup do
    @author = create_member(name: "Maple")
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Reader")
    @forum = Category.create!(name: "Club").forums.create!(name: "Workshop", access_mode: "public")
    @topic = @forum.start_topic(@author, "Discussion", "Original cited post")
    @target = @topic.posts.sole
    @body = "Faces :) :-D :rain: :rainy:\n#{VIDEO}\n[url=#{EXPLICIT}]Label[/url]\n[quote=Maple]Cited text[/quote]"
    @post = @topic.posts.create!(member: @author, body: @body, markup: "bbcode",
      smileys_enabled: false, auto_links_enabled: false)
    @ordinary = @topic.posts.create!(member: @author, body: @body, markup: "bbcode")
    image = Base64.strict_decode64("R0lGODlhDgAOAIAAAEdwTAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQFAAAAACwAAAAADgAOAAACDIyPqcvtD6OctNqrCgA7")
    preview = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
    @art = ForumArtwork.create!(source: "club", original_id: 1, kind: "smiley", label: "Rain",
      codes: [":rain:", ":rainy:"], position: 0, picker_row: 0, visible: true, original: image, preview: preview)
    @art.set_published!(true)
  end

  test "topic and print keep flags isolated per post with custom artwork explicit links inline photos and citations" do
    sign_in(@author)
    post post_images_path(@post), params: { image: file_fixture_upload("landscape.png", "image/png"), alt_text: "Protected photo" }
    assert_response :see_other
    image = PostImage.sole
    @post.update!(body: @body + "\n{{photo:#{image.id}}}")
    PostCitation.create!(post: @post, quoted_post: @target, byte_offset: @body.index("[quote="),
      body_sha256: Digest::SHA256.hexdigest(@post.reload.body))
    delete session_path
    get topic_path(@topic)
    assert_response :success
    assert_select "article#post-#{@post.id} .body.no-auto-links" do
      assert_select ".smiley, a[href=?]", VIDEO, count: 0
      assert_select "a[href=?]", EXPLICIT, text: "Label"
      assert_select "cite a[href=?]", post_path(@target), text: "Maple"
      assert_select ".inline-photo img[src=?]", post_image_path(@post, image)
    end
    assert_select "article#post-#{@ordinary.id} .body:not(.no-auto-links)" do
      assert_select ".smiley", count: 4
      assert_select ".board-face-#{@art.id}", count: 2
      assert_select "a[href=?]", VIDEO
    end
    get print_topic_path(@topic, photos: 1)
    assert_response :success
    assert_select "article#post-#{@post.id} .body.no-auto-links" do
      assert_select ".smiley, a[href=?]", VIDEO, count: 0
      assert_select "cite a[href=?]", post_path(@target)
      assert_select ".inline-photo img[src=?]", post_image_path(@post, image)
    end
  end

  test "author preview and visual editor fragment use stored flags and keep live protected photo placement" do
    sign_in(@author)
    post post_images_path(@post), params: { image: file_fixture_upload("landscape.png", "image/png"), alt_text: "Protected photo" }
    image = PostImage.sole
    @body += "\n{{photo:#{image.id}}}"
    @post.update!(body: @body)
    get edit_post_path(@post)
    assert_response :success
    assert_select "form#composer[data-preview-url=?]", preview_path(post_id: @post.id)
    assert_select "template.initial-document .smiley, template.initial-document a[href=?]", VIDEO, count: 0
    assert_select "template.initial-document a[href=?]", EXPLICIT
    assert_select "[data-tool=smile][disabled], [data-tool=youtube][disabled]", count: 2
    assert_select ".smiley-grid [data-smiley]", count: 0
    assert_select ".smiley-picker[data-aliases='{}']"
    assert_select "#preview .body.no-auto-links"

    post preview_path(post_id: @post.id), params: { body: @body, markup: "bbcode", smileys_enabled: true, auto_links_enabled: true }, as: :json
    assert_response :success
    visual = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html"))
    assert_empty visual.css(".smiley, img, a[href='#{VIDEO}']")
    assert_equal "Label", visual.at_css("a[href='#{EXPLICIT}']").text
    assert_includes visual.text, "{{photo:#{image.id}}}"

    post preview_path, params: { body: @body, markup: "bbcode", post_id: @post.id }, as: :json
    assert_response :success
    live = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html"))
    assert_empty live.css(".smiley, a[href='#{VIDEO}']")
    assert live.at_css("img[src='#{post_image_path(@post, image)}']")

    patch post_path(@post), params: { body: @body, markup: "bbcode", intent: "preview", revision_number: @post.revision_number }
    assert_response :success
    assert_select "#preview .body.no-auto-links a[href=?]", EXPLICIT
    assert_select "#preview img[src=?]", post_image_path(@post, image)
    assert_select "#preview .smiley, #preview a[href=?]", VIDEO, count: 0

    patch post_path(@post), params: { body: @body + "\nUpdated", markup: "bbcode", revision_number: @post.revision_number,
      smileys_enabled: "1", auto_links_enabled: "1" }
    assert_response :see_other
    assert_not @post.reload.smileys_enabled?
    assert_not @post.auto_links_enabled?
    get history_post_path(@post)
    assert_response :success
    assert_select ".body.no-auto-links", count: 2
    assert_select ".body .smiley, .body a[href=?]", VIDEO, count: 0
  end

  test "staff and moderation confirmations respect stored flags while unrelated previews use defaults" do
    sign_in(@reader)
    post preview_path(post_id: @post.id), params: { body: @body, markup: "bbcode" }, as: :json
    assert_response :forbidden
    post preview_path, params: { body: @body, markup: "bbcode", smileys_enabled: false, auto_links_enabled: false }, as: :json
    assert_response :success
    ordinary = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html"))
    assert_equal 4, ordinary.css(".smiley").size
    assert ordinary.at_css("a[href='#{VIDEO}']")
    delete session_path
    sign_in(@owner)
    get edit_staff_post_path(@post)
    assert_response :success
    assert_select "#preview .no-auto-links"
    assert_select "template.initial-document .smiley, template.initial-document a[href=?]", VIDEO, count: 0
    patch staff_post_path(@post), params: { revision: PostRemoval.revision(@post), body: @body, markup: "bbcode", intent: "preview" }
    assert_response :success
    assert_select "#preview .body.no-auto-links a[href=?]", EXPLICIT
    assert_select "#preview .smiley, #preview a[href=?]", VIDEO, count: 0
    [new_post_removal_path(@post), edit_post_edit_lock_path(@post), new_post_forum_ban_path(@post)].each do |path|
      get path
      assert_response :success
      assert_select ".body.no-auto-links a[href=?]", EXPLICIT
      assert_select ".body .smiley, .body a[href=?]", VIDEO, count: 0
    end
  end
end
