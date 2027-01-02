require "test_helper"

class ComposerPhotosTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Painter")
    @owner = create_member(name: "Curator")
    @forum = Category.create!(name: "Art").forums.create!(name: "Studio", access_mode: "public")
    @topic = @forum.start_topic(@owner, "Summer", "Seaside")
    @data = { submission_key: SecureRandom.uuid, body: "A private note @Curator", alt_text: "Sand and sea" }
    sign_in @author
  end

  test "new topic and reply publish one protected photo each, even with repeated submissions" do
    [@forum, @topic].each do |destination|
      topic = destination == @forum
      get topic ? new_forum_topic_path(@forum) : topic_path(@topic)
      assert_select "form#composer[enctype='multipart/form-data']" do
        assert_select "input[name=image][type=file]"
        assert_select "input[name=alt_text][maxlength='250']"
        assert_select "button[value=save][formnovalidate]:not([formenctype])"
      end
      data = @data.merge(submission_key: SecureRandom.uuid, member_id: @owner.id)
      data[:body_title] = "Paintings" if topic
      path = topic ? forum_topics_path(@forum) : topic_posts_path(@topic)
      assert_difference(["Post.count", "Submission.count", "PostImage.count", "Alert.count"], 1) do
        2.times do
          post path, params: data.merge(image: photo)
          assert_response :see_other
        end
      end
      image = PostImage.last
      assert_equal Post.last, image.post
      assert_equal @author, image.member
      assert_equal "Sand and sea", image.alt_text
      assert image.jpeg.start_with?(BoardImage::JPEG_HEADER)
      url = post_image_path(image.post, image)
      get url
      assert_response :success
      assert_equal "image/jpeg", response.media_type
      assert_no_difference "PostImage.count" do
        post path, params: data.merge(image: photo, alt_text: "Other caption")
        assert_response :conflict
      end
    end
    @forum.update!(access_mode: "staff")
    get post_image_path(Post.last, PostImage.last)
    assert_response :not_found
  end

  test "bad image or description keeps the text and leaves no post, review, poll, upload or alert" do
    input = @data.merge(body_title: "Paintings", poll_question: "Where?", poll_options: "Hill\nBeach")
    fake = Rack::Test::UploadedFile.new(StringIO.new("<svg/>"), "image/png", true, original_filename: "photo.png")
    assert_no_difference %w[Post.count PostImage.count PostReview.count Poll.count Submission.count Alert.count Topic.count] do
      [{ image: fake }, { image: photo, alt_text: "   " }, { image: photo, alt_text: "two\nlines" },
        { image: "fake" }, { image: photo, alt_text: { key: "fake" } }, {}].each do |request|
        post forum_topics_path(@forum), params: input.merge(request)
        assert_response :unprocessable_content
        assert_select "#body", text: @data[:body]
        assert_select "input#title[value='Paintings']"
        assert_select ".compose-photo[open]"
      end
      stub_const(PostImage, :MEMBER_QUOTA, 1) do
        post forum_topics_path(@forum), params: input.merge(image: photo)
        assert_response :unprocessable_content
        assert_includes response.body, "20 MB allowance"
        assert_select "#body", text: @data[:body]
        assert_select "#alt_text[value='Sand and sea']"
      end
    end
  end

  test "preview does not store a file and a saved draft keeps its private photo" do
    assert_no_difference %w[Post.count PostImage.count Alert.count Submission.count] do
      post topic_posts_path(@topic), params: @data.merge(intent: "preview", image: photo)
      assert_response :success
      assert_select "#preview .body", /private note/
      assert_empty DraftPhoto.all
      assert_select "#preview img, #preview figcaption:not(:empty)", 0
      post topic_posts_path(@topic), params: @data.merge(intent: "save", image: photo)
      assert_redirected_to drafts_path
      assert_equal @data[:body], Draft.sole.body
      get topic_path(@topic)
      assert_select "#alt_text[value='Sand and sea']", count: 0
      assert_select ".photo-list .photo-description[value='Sand and sea']"
      assert_equal "Sand and sea", DraftPhoto.sole.alt_text
      post topic_posts_path(@topic), params: @data.merge(intent: "publish", draft_version: Draft.sole.version, image: photo, alt_text: "")
      assert_response :unprocessable_content
      assert_equal @data[:body], Draft.sole.body
    end
  end

  test "a first post carries its private photo into review" do
    BoardSetting.current.update!(review_first_post: true)
    get topic_path(@topic)
    assert_select ".compose-photo"
    assert_no_difference %w[Post.count PostImage.count Alert.count] do
      post topic_posts_path(@topic), params: @data.merge(image: photo)
      assert_redirected_to my_submissions_path
    end
    assert_equal PostReview.sole, DraftPhoto.sole.post_review
    assert_equal "Sand and sea", DraftPhoto.sole.alt_text
    follow_redirect!
    assert_select "img[src='#{draft_photo_path(DraftPhoto.sole)}'][alt='Sand and sea']"
  end

  test "the upload budget is shared with the existing post upload endpoint" do
    entry = @topic.posts.create!(member: @author, body: "Earlier post")
    20.times do
      post post_images_path(entry), params: { image: "bad" }
      assert_response :unprocessable_content
    end
    assert_no_difference %w[Post.count PostImage.count Alert.count] do
      post topic_posts_path(@topic), params: @data.merge(image: photo)
      assert_response :too_many_requests
      assert_select "#body", text: @data[:body]
      assert_equal "600", response.headers["Retry-After"]
    end
  end

  private

  def photo = file_fixture_upload("landscape.png", "image/png")
end
