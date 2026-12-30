require "test_helper"

class PostImagesTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Painter")
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Art").forums.create!(name: "Studio", access_mode: "public")
    @topic = @forum.start_topic(@author, "Seaside", "A day by the shore")
    @entry = @topic.posts.create!(member: @author, body: "A summer scene")
    @description = 'Blue water near "Long Island" <pier>'
    sign_in @author
  end

  test "an author attaches an accessible photo and readers fetch only the converted JPEG" do
    get topic_path(@topic)
    assert_select "form[action=?][enctype='multipart/form-data']", post_images_path(@entry) do
      assert_select "input[type=file][name=image][required]"
      assert_select "input[name=alt_text][maxlength='250'][required]"
    end
    upload
    assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{@entry.id}")
    image = PostImage.sole
    assert_equal @author, image.member
    assert_equal @entry, image.post
    assert_equal @description, image.alt_text
    assert image.jpeg.start_with?("\xff\xd8\xff".b)
    assert_not PostImage.for_page(@topic.posts).fetch(@entry.id).first.has_attribute?(:jpeg)
    url = post_image_path(@entry, image)

    visitor = open_session
    visitor.get topic_path(@topic)
    visitor.assert_select ".post-photos img[src=?][loading=lazy]", url
    assert_equal @description, visitor.css_select(".post-photos img").first["alt"]
    visitor.assert_select ".post-photo-add", 0
    visitor.assert_select ".post-photos form", 0
    visitor.get url
    visitor.assert_response :success
    assert_equal "image/jpeg", visitor.response.media_type
    assert_equal "no-store", visitor.response.headers["Cache-Control"]
    assert_equal "nosniff", visitor.response.headers["X-Content-Type-Options"]
    assert_equal "same-origin", visitor.response.headers["Cross-Origin-Resource-Policy"]
    assert_equal image.jpeg, visitor.response.body.b
    get topic_path(@topic)
    assert_select ".post-photos form[action=?]", url
    assert_difference "PostImage.count", -1 do
      delete url
      assert_response :see_other
    end
    get url
    assert_response :not_found
  end

  test "a hidden or moved post cannot leak its image even via an old URL" do
    upload
    url = post_image_path(@entry, PostImage.sole)
    get post_image_path(@topic.posts.first, PostImage.sole)
    assert_response :not_found
    delete post_image_path(@topic.posts.first, PostImage.sole)
    assert_response :not_found
    hidden = hide(@entry)
    get url
    assert_response :not_found
    delete url
    assert_response :not_found
    moderator = open_session
    moderator.sign_in(@owner)
    moderator.get url
    moderator.assert_response :not_found
    assert_equal 1, PostImage.count
    PostRemoval.change!(hidden, actor: @owner, revision: PostRemoval.revision(hidden), restore: true, reason: "Reviewed")
    get url
    assert_response :success
    elsewhere = @forum.category.forums.create!(name: "Restricted", access_mode: "staff")
    @topic.update!(forum: elsewhere)
    get url
    assert_response :not_found
    upload
    assert_response :not_found
    moderator.get url
    moderator.assert_response :success
    @topic.update!(forum: @forum)
    assert_difference "PostImage.count", -1 do
      delete post_path(@entry), params: { revision_number: @entry.revision_number }
      assert_response :see_other
    end
    get url
    assert_response :not_found
  end

  test "inline markers place only existing photos from the current post" do
    upload
    image = PostImage.sole
    other = @topic.posts.first
    upload(other)
    foreign = PostImage.last
    marker = "{{photo:#{image.id}}}"
    foreign_marker = "{{photo:#{foreign.id}}}"
    url = post_image_path(@entry, image)
    PostMarkup::FORMATS.each_key do |format|
      @entry.update!(markup: format, body: "Before\n#{marker}\nAfter\n#{foreign_marker}")
      visitor = open_session
      visitor.get topic_path(@topic)
      visitor.assert_select "#post-#{@entry.id} .body .inline-photo img[src=?][alt=?]", url, @description
      visitor.assert_select "#post-#{@entry.id} .post-photos img", 0
      visitor.assert_select "#post-#{@entry.id} img[src=?]", post_image_path(other, foreign), 0
      assert_includes visitor.css_select("#post-#{@entry.id} .body").first.text, foreign_marker
    end
    get edit_post_path(@entry)
    assert_select "button[data-inline-photo=?]", marker
    assert_select "button[data-inline-photo=?]", foreign_marker, 0
    assert_includes css_select("textarea#body").first.text, marker
    post preview_path, params: { post_id: @entry.id, body: marker, markup: "bbcode" }
    assert_response :success
    preview = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html"))
    assert_equal url, preview.at_css("img")["src"]
    post preview_path, params: { body: marker, markup: "bbcode" }
    assert_response :success
    assert_empty Nokogiri::HTML5.fragment(response.parsed_body.fetch("html")).css("img")
    delete url
    get topic_path(@topic)
    assert_select "#post-#{@entry.id} .inline-photo img", 0
  end

  test "inline photos remain literal within code and quotes and cannot bypass permissions" do
    upload
    image = PostImage.sole
    marker = "{{photo:#{image.id}}}"
    sources = {
      "plain" => "> #{marker}",
      "bbcode" => "[quote]\n#{marker}\n[/quote]\n[code]\n#{marker}\n[/code]",
      "markdown" => "> #{marker}\n```\n#{marker}\n```"
    }
    sources.each do |markup, body|
      @entry.update!(markup: markup, body: body)
      get topic_path(@topic)
      assert_select "#post-#{@entry.id} .body img", 0
      assert_select "#post-#{@entry.id} .post-photos img", 1
    end
    @entry.update!(body: marker)
    get print_topic_path(@topic)
    assert_select "#post-#{@entry.id} .body img", 0
    get print_topic_path(@topic, photos: 1)
    assert_select "#post-#{@entry.id} .body img[src=?]", post_image_path(@entry, image)

    hidden = @forum.category.forums.create!(name: "Private", access_mode: "staff")
    @topic.update!(forum: hidden)
    get post_image_path(@entry, image)
    assert_response :not_found
    post preview_path, params: { post_id: @entry.id, body: marker, markup: "plain" }
    assert_response :not_found
  end

  test "all mutations require the original author and current edit permission" do
    upload
    url = post_image_path(@entry, PostImage.sole)
    outsider = open_session
    outsider.post post_images_path(@entry)
    outsider.assert_redirected_to new_session_path
    outsider.sign_in(@owner)
    outsider.delete url
    outsider.assert_response :forbidden
    outsider.post post_images_path(@entry)
    outsider.assert_response :forbidden

    @topic.update!(locked: true)
    assert_blocked(url, :forbidden)
    @topic.update!(locked: false)
    setting = BoardSetting.current
    setting.update!(read_only: true)
    assert_blocked(url, :unprocessable_content)
    setting.update!(read_only: false)
    grant = @forum.forum_grants.create!(audience: "members", can_view: true, can_read: true, can_edit: false)
    assert_blocked(url, :forbidden)
    grant.destroy!
    @entry.update_columns(created_at: @entry.created_at - 365.days)
    assert_blocked(url, :forbidden)
    @entry.update_columns(created_at: Time.current)
    @author.update!(suspended_at: Time.current)
    upload
    assert_redirected_to new_session_path
    delete url
    assert_redirected_to new_session_path
    assert_equal 1, PostImage.count
  end

  test "missing descriptions, forged content types and malformed files are rejected" do
    assert_no_difference "PostImage.count" do
      [nil, "   ", "a" * 251, "two\nlines", { fake: "description" }].each do |text|
        post post_images_path(@entry), params: { image: landscape, alt_text: text }
        assert_response :unprocessable_content
      end
      fake = Rack::Test::UploadedFile.new(StringIO.new("<svg/>"), "image/png", true, original_filename: "photo.png")
      [nil, "file.jpg", fake].each do |image|
        post post_images_path(@entry), params: { image: image, alt_text: @description }
        assert_response :unprocessable_content
        assert_select "details[open] input[name=alt_text]"
        assert_equal @description, css_select("input[name=alt_text]").first["value"]
      end
    end
  end

  test "stale edits cannot mutate a newly hidden post or use a suspended author" do
    previous = PostRemoval.revision(@entry)
    upload
    refute_equal previous, PostRemoval.revision(@entry.reload)
    image_id = PostImage.sole.id
    stale = Post.find(@entry.id)
    hide(@entry)
    assert_raises(ActiveRecord::RecordNotFound) { PostImage.remove!(stale, @author, image_id) }
    assert_equal 1, PostImage.count
    other = @topic.posts.first
    upload(other)
    @author.update!(suspended_at: Time.current)
    assert_raises(ForumWrite::Forbidden) { PostImage.remove!(other, @author, PostImage.last.id) }
    assert_equal 2, PostImage.count
  end

  test "the fourth photo fills a post and deleting one frees its slot" do
    4.times do
      upload
      assert_response :see_other
    end
    get topic_path(@topic)
    assert_select "form[action=?]", post_images_path(@entry), 0
    upload
    assert_response :unprocessable_content
    assert_equal 4, PostImage.count
    delete post_image_path(@entry, PostImage.first)
    upload
    assert_response :see_other
    assert_equal 4, PostImage.count
  end

  test "the account quota counts converted bytes even on hidden posts" do
    assert_equal 20.megabytes, PostImage::MEMBER_QUOTA
    upload
    size = PostImage.sole.jpeg.bytesize
    hide(@entry)
    other = @topic.posts.first
    stub_const(PostImage, :MEMBER_QUOTA, size * 2 - 1) do
      upload(other)
      assert_response :unprocessable_content
      assert_equal 1, PostImage.count
      assert_includes response.body, "20 MB allowance"
    end
    stub_const(PostImage, :MEMBER_QUOTA, size * 2) do
      upload(other)
      assert_response :see_other
      assert_equal 2, PostImage.count
    end
  end

  private

  def landscape
    file_fixture_upload("landscape.png", "image/png")
  end

  def upload(entry = @entry)
    post post_images_path(entry), params: { image: landscape, alt_text: @description, member_id: @owner.id }
  end

  def hide(entry)
    entry.reload
    PostRemoval.change!(entry, actor: @owner, revision: PostRemoval.revision(entry), restore: false, reason: "Review")
  end

  def assert_blocked(url, status)
    assert_no_difference "PostImage.count" do
      upload
      assert_response status
      delete url
      assert_response status
    end
    get topic_path(@topic)
    assert_select "form[action=?]", post_images_path(@entry), 0
    assert_select "form[action=?]", url, 0
  end
end
