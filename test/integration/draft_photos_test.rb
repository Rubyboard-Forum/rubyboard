require "test_helper"

class DraftPhotosTest < ActionDispatch::IntegrationTest
  setup do
    @writer = create_member(name: "Lea")
    @owner = create_member(name: "Lou", role: "owner")
    @forum = Category.create!(name: "Lab").forums.create!(name: "Film")
    @topic = @forum.start_topic(@owner, "Prints", "What did you develop?")
    @parent = @topic.posts.first
    @path = topic_posts_path(@topic)
    @key = SecureRandom.uuid
    sign_in @writer
  end

  test "a paste saves before typing and recovery keeps private captions, a reply target and its version" do
    image = upload(alt_text: "", body: "", reply_to_id: @parent.id)
    assert_equal 1, Draft.count
    assert_empty PostImage.all
    assert_equal @parent.id, Draft.sole.reply_context.fetch("reply_to_id")
    get draft_photo_path(image)
    assert_response :success
    assert_equal image.jpeg, response.body.b
    assert_equal "image/jpeg", response.media_type
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_equal "same-origin", response.headers["Cross-Origin-Resource-Policy"]
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]

    post @path, params: form
    assert_response :unprocessable_content
    assert_equal 1, DraftPhoto.count
    description = %q{Glass & "brass" <lens>}
    save(form.merge(photo_descriptions: { image.id.to_s => description }, body: "A lens\n#{image.marker}"))
    assert_response :success
    image.reload
    assert_equal description, image.alt_text
    assert_not_includes image.alt_text_before_type_cast, "brass"
    assert_not_includes image.encoded_data_before_type_cast, Base64.strict_encode64(image.jpeg)
    assert_not_includes Draft.sole.reply_context_before_type_cast, "reply_to_id"

    phone = open_session
    phone.sign_in @writer
    phone.get topic_path(@topic)
    phone.assert_select ".reply-target input[checked][value='#{@parent.id}']"
    phone.assert_select ".photo-list img[src='#{draft_photo_path(image)}']"
    assert_equal description, phone.css_select(".photo-description").first["value"]
    assert_equal Draft.sole.version, phone.css_select("input[name=draft_version]").first["value"]
    assert_equal "A lens\n#{image.marker}", phone.css_select("#body").first.text.delete_prefix("\n")
    phone.get drafts_path
    phone.assert_select ".inline-photo img[src='#{draft_photo_path(image)}']"
  end

  test "preview, publishing and retry keep four placements and code examples separate" do
    PostImage.create!(post: @parent, member: @owner, jpeg: "Other", alt_text: "Unrelated")
    photos = 4.times.map { |i| upload(alt_text: "View #{i}") }
    count = PostImage.bytes_for(@writer)
    assert_equal DraftPhoto.sum(:byte_size), count
    save(form.merge(image: file, alt_text: "One too many"))
    assert_response :unprocessable_content
    assert_equal 4, DraftPhoto.count
    a, b, c, d = photos
    body = "Gelée\n#{d.marker}\n#{c.marker}\n> #{a.marker}\n\n```\n#{b.marker}\n```\n#{a.marker}"
    data = form.merge(body: body)
    post preview_path, params: data, as: :json
    assert_response :success
    html = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html"))
    assert_equal [d, c, a].map { |photo| draft_photo_path(photo) }, html.css(".inline-photo img").map { |img| img["src"] }
    assert_equal b.marker, html.css("pre").text.strip
    assert_includes response.parsed_body.fetch("attachments"), draft_photo_path(b)
    captions = data[:photo_descriptions].merge(a.id.to_s => %q{" onload="bad"})
    post preview_path, params: data.merge(photo_descriptions: captions), as: :json
    assert_empty Nokogiri::HTML5.fragment(response.parsed_body["html"]).css("[onload]")

    assert_difference "PostImage.count", 4 do
      assert_difference "Post.count", 1 do
        2.times do
          post @path, params: data
          assert_response :see_other
        end
      end
    end
    published = @topic.posts.last
    images = PostImage.where(post: published).order(:id).to_a
    assert_equal photos.map(&:jpeg), images.map(&:jpeg)
    assert_equal photos.map(&:alt_text), images.map(&:alt_text)
    assert_equal "Gelée\n{{photo:#{images.last.id}}}\n{{photo:#{images[2].id}}}\n> #{a.marker}\n\n```\n#{b.marker}\n```\n{{photo:#{images.first.id}}}", published.body
    assert_equal count, PostImage.bytes_for(@writer)
    assert_empty DraftPhoto.all
    assert_empty Draft.all
    get draft_photo_path(a)
    assert_response :not_found
    get topic_path(@topic)
    assert_select "#post-#{published.id} .inline-photo img", 3
    assert_select "#post-#{published.id} .post-photos img", 1
  end

  test "a draft is private even from a moderator and a copied link stops working on a forum move" do
    photo = upload
    url = draft_photo_path(photo)
    stranger = open_session
    stranger.get url
    assert_not_equal "image/jpeg", stranger.response.media_type
    [create_member(name: "Jay"), @owner].each do |actor|
      other = open_session
      other.sign_in actor
      other.get url
      other.assert_response :not_found
      other.post preview_path, params: form.merge(body: photo.marker), as: :json
      assert_not_includes other.response.body, url
      other.post @path, params: form.merge(intent: "save", remove_photos: [photo.id]), headers: json
      other.assert_response :conflict
      assert_equal 1, DraftPhoto.count
    end
    @topic.update!(forum: @forum.category.forums.create!(name: "Staff", access_mode: "staff"))
    get url
    assert_response :not_found
    get drafts_path
    assert_not_includes response.body, url
    archive(@writer) { |zip| assert_nil zip.find_entry("draft-photos/#{photo.id}.jpg") }
  end

  test "a stale device cannot overwrite or remove newer photos" do
    a = upload
    stale = form
    b = upload
    save(stale.merge(remove_photos: [a.id]))
    assert_response :conflict
    post @path, params: stale
    assert_response :conflict
    delete draft_path(Draft.sole), params: stale.slice(:draft_version)
    assert_equal 2, DraftPhoto.count

    data = form
    post @path, params: data.except(:photo_descriptions)
    assert_response :conflict
    save(data.merge(remove_photos: [a.id, "9999999"]))
    assert_response :conflict
    assert_equal 2, DraftPhoto.count
    save(data.merge(remove_photos: [a.id], body: "The next print\n#{a.marker}\n#{b.marker}"))
    assert_response :success
    assert_equal "The next print\n\n#{b.marker}", response.parsed_body["body"]
    assert_equal [b.id], DraftPhoto.ids
    delete draft_path(Draft.sole), params: { draft_version: Draft.sole.version }
    assert_empty DraftPhoto.all
    assert_equal 0, PostImage.bytes_for(@writer)
  end

  test "a large image gets an encrypted smaller copy with the same access checks" do
    stub_const(DraftPhoto, :THUMBNAIL_THRESHOLD, 1) do
      save(form.merge(image: file, alt_text: "Enlarger"))
    end
    assert_response :success
    photo = DraftPhoto.sole
    url = draft_photo_path(photo, preview: 1)
    assert_equal url, response.parsed_body.dig("photo", "url")
    assert_equal photo.byte_size + photo.thumbnail_size, MediaBudget.used
    get url
    assert_response :success
    assert_equal [480, 240], BoardImage.jpeg_size(response.body.b)
    assert_equal photo.thumbnail_size, response.body.bytesize
    assert_not_includes photo.encoded_thumbnail_before_type_cast, Base64.strict_encode64(response.body.b)
    visitor = open_session
    visitor.sign_in @owner
    visitor.get url
    visitor.assert_response :not_found
    post @path, params: form
    assert_response :see_other
    assert_equal photo.byte_size, MediaBudget.used
    get url
    assert_response :not_found
  end

  test "quota includes private files and posting converts rather than double charging" do
    photo = upload
    stub_const(PostImage, :MEMBER_QUOTA, photo.byte_size) do
      save(form.merge(image: file, alt_text: "Second"))
      assert_response :unprocessable_content
      assert_equal 1, DraftPhoto.count
      assert_equal photo.byte_size, MediaBudget.used
      post @path, params: form
      assert_response :see_other
      assert_equal photo.byte_size, MediaBudget.used
      assert_equal photo.byte_size, PostImage.bytes_for(@writer)
    end
  end

  test "retention clears only parsed placements and rejects an old form" do
    photo = upload
    save(form.merge(body: "A café\n#{photo.marker}\n> #{photo.marker}", reply_to_id: @parent.id))
    old = form
    travel 31.days do
      get draft_photo_path(photo)
      assert_not_equal "image/jpeg", response.media_type
      DraftPhoto.purge_expired!
      assert_empty DraftPhoto.all
      assert_equal "A café\n\n> #{photo.marker}", Draft.sole.body
      assert_equal @parent.id, Draft.sole.reply_context["reply_to_id"]
      assert_not_equal old[:draft_version], Draft.sole.version
      sign_in @writer
      save(old)
      assert_response :conflict
      get topic_path(@topic)
      assert_select ".notice", /photos expired/
    end
  end

  test "the author export includes files and descriptions without sharing the submission key" do
    photo = upload
    archive(@writer) do |zip|
      assert_equal photo.jpeg, zip.read("draft-photos/#{photo.id}.jpg").b
      lines = zip.read("data.jsonl")
      assert_includes lines, photo.alt_text
      assert_not_includes lines, @key
      assert_includes zip.read("index.html"), "draft-photos/#{photo.id}.jpg"
    end
  end

  test "private photos wait for approval and move to the public post exactly once" do
    BoardSetting.current.update!(review_first_post: true)
    photo = upload
    data = form.merge(body: "The finished print\n#{photo.marker}", reply_to_id: @parent.id)
    2.times do
      post @path, params: data
      assert_redirected_to my_submissions_path
    end
    review = PostReview.sole
    assert_equal review.id, photo.reload.post_review_id
    assert_empty Draft.all
    assert_empty PostImage.all
    get draft_photo_path(photo)
    assert_response :success
    visitor = open_session
    visitor.sign_in create_member(name: "Viewer")
    visitor.get draft_photo_path(photo)
    visitor.assert_response :not_found
    staff = open_session
    staff.sign_in @owner
    staff.get post_reviews_path
    staff.assert_select ".inline-photo img[src='#{draft_photo_path(photo)}']"
    staff.get draft_photo_path(photo)
    staff.assert_response :success
    staff.patch post_review_path(review), params: { decision: "approved", reason: "A good print" }
    assert_equal "approved", review.reload.decision
    assert_equal @parent, PostImage.sole.post.reply_to
    assert_equal photo.jpeg, PostImage.sole.jpeg
    assert_empty DraftPhoto.all
    post @path, params: data
    assert_response :see_other
    assert_equal 1, PostImage.count
  end

  test "withdrawal returns the photo and reply link to the writer, decline removes the bytes" do
    BoardSetting.current.update!(review_first_post: true)
    photo = upload
    post @path, params: form.merge(reply_to_id: @parent.id)
    patch recover_post_review_path(PostReview.pending.sole)
    assert_equal Draft.sole.id, photo.reload.draft_id
    assert_equal @parent.id, Draft.sole.reply_context["reply_to_id"]
    assert_nil photo.post_review_id
    @key = Draft.sole.submission_key
    post @path, params: form
    PostReview.pending.sole.decide!(@owner, "declined", "Off topic")
    assert_empty DraftPhoto.all
    assert_empty PostImage.all
    assert_equal 0, PostImage.bytes_for(@writer)
  end

  test "taking down a published inline photo removes only the placement and keeps revision history" do
    photo = upload
    post @path, params: form.merge(body: "A lens\n#{photo.marker}\nThe end")
    published = PostImage.sole.post
    image = PostImage.sole
    published.update!(body: "#{published.body}\n> {{photo:#{image.id}}}")
    original = published.body
    delete post_image_path(published, image), params: { version: image.description_version }
    assert_response :see_other
    assert_empty PostImage.all
    assert_equal "A lens\n\nThe end\n> {{photo:#{image.id}}}", published.reload.body
    assert_equal original, published.revisions.sole.body
    assert_equal 1, published.revision_number
  end

  test "a stricter link limit and a long imported body cannot leave a deleted placement behind" do
    photo = upload
    post @path, params: form.merge(body: "A lens\n#{photo.marker}")
    image = PostImage.sole
    published = image.post
    legacy = ("Long notes. " * 900) + "\nhttps://example.org/\n"
    published.update_column(:body, legacy + "{{photo:#{image.id}}}")
    BoardSetting.current.update!(links_per_post: 0)
    delete post_image_path(published, image)
    assert_response :see_other
    assert_empty PostImage.all
    assert_equal legacy, published.reload.body
    assert_equal legacy + "{{photo:#{image.id}}}", published.revisions.sole.body
    refute published.update(body: legacy + "more")
  end

  test "a picture-only post still has readable text when the author removes the last photo" do
    photo = upload
    post @path, params: form.merge(body: photo.marker)
    image = PostImage.sole
    delete post_image_path(image.post, image)
    assert_response :see_other
    assert_equal I18n.t("photos.removed"), @topic.posts.last.body
  end

  test "a board transfer counts private material without writing private bytes or orphaned placements" do
    BoardSetting.current.update!(review_first_post: true)
    post forum_topics_path(@forum), params: { submission_key: SecureRandom.uuid, body_title: "A private topic",
      body: "A work in progress", image: file, alt_text: "Unseen print" }
    assert_equal 1, PostReview.pending.count
    photo = upload
    save(form.merge(body: "Unfinished\n#{photo.marker}", reply_to_id: @parent.id, quote_ids: [@parent.id]))
    assert_response :success
    empty = @forum.start_topic(@owner, "A new page", "Waiting for comments")
    post topic_posts_path(empty), params: { intent: "save", submission_key: SecureRandom.uuid,
      body: "", quote_ids: [empty.posts.first.id] }
    assert_redirected_to drafts_path
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      counts = BoardMove::Export.run(root)
      assert_equal 1, counts["draft"]
      assert_equal 0, counts.fetch("draft_file", 0)
      rows = []
      BoardMove::Package.new(root).each { |record| rows << record }
      assert_equal "Unfinished\n", rows.find { |row| row["type"] == "draft" }["body"]
      omissions = rows.select { |row| row["type"] == "issue" }.index_by { |row| row["kind"] }
      %w[draft_photo draft_reply pending_photo empty_draft].each do |kind|
        assert_match(/\A1 /, omissions.fetch(kind).fetch("reason"))
      end
      assert_match(/\A2 /, omissions.fetch("draft_quote").fetch("reason"))
      assert_not_includes rows.to_json, "Unseen print"
      assert_not_includes rows.to_json, photo.marker
    end
  end

  test "an upload submitted without JavaScript survives review retries before and after approval" do
    BoardSetting.current.update!(review_first_post: true)
    3.times do |index|
      post @path, params: { submission_key: @key, body: "One exposure", image: file, alt_text: "A print" }
      assert_response :see_other
      PostReview.sole.decide!(@owner, "approved", "Fine") if index == 1
    end
    assert_equal 1, PostImage.count
    assert_empty DraftPhoto.all
  end

  private

  def json = { "Accept" => "application/json" }
  def file = file_fixture_upload("landscape.png", "image/png")

  def form
    draft = Draft.working.find_by(member: @writer)
    photos = draft ? draft.draft_photos.metadata.index_by(&:id).transform_values(&:alt_text) : {}
    { submission_key: @key, draft_version: draft&.version, body: draft&.body.presence || "My print",
      reply_to_id: draft&.reply_context&.dig("reply_to_id"), markup: "markdown",
      photo_descriptions: photos.transform_keys(&:to_s) }.compact
  end

  def save(fields)
    post @path, params: fields.merge(intent: "save"), headers: json
  end

  def upload(**fields)
    save(form.merge(image: file, alt_text: "Window light").merge(fields))
    assert_response :success
    result = response.parsed_body
    row = DraftPhoto.find(result.dig("photo", "id"))
    assert_equal draft_photo_path(row), result.dig("photo", "url")
    assert_equal Draft.sole.version, result["version"]
    row
  end

  def archive(member)
    io = PersonalArchive.new(member).build
    Zip::File.open_buffer(io.read) { |zip| yield zip }
  ensure
    io&.close
  end
end
