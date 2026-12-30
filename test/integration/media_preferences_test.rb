require "test_helper"

class MediaPreferencesTest < ActionDispatch::IntegrationTest
  FIELDS = %i[show_images show_videos show_signatures show_avatars].freeze
  VIDEO = "https://youtu.be/AbC_xYz-123".freeze
  SIGNATURE = "Seaside notes".freeze

  setup do
    @author = create_member(name: "Painter", signature: SIGNATURE, avatar_version: "a" * 24)
    @reader = create_member(name: "Reader", avatar: "blue")
    @forum = Category.create!(name: "Art").forums.create!(name: "Studio")
    @topic = @forum.start_topic(@author, "Seaside", "A day by the shore")
    @entry = @topic.posts.first
    @inline = attach('Waves <and> rocks')
    @other = attach("Evening sky")
    @marker = "{{photo:#{@inline.id}}}"
    @entry.update!(body: "North coast\n#{@marker}\n#{VIDEO}", markup: "markdown")
    @inline_url = post_image_path(@entry, @inline)
    @other_url = post_image_path(@entry, @other)
    @avatar_url = member_avatar_path(@author, version: @author.avatar_version)
  end

  test "a member can switch each control off and back on without changing another reader or the post" do
    get topic_path(@topic)
    assert_visible_media
    sign_in(@reader)
    get edit_profile_path
    FIELDS.each do |field|
      assert_select "label[for=member_#{field}] input[checked][aria-describedby=media-help]"
    end
    update_reader(show_images: "0")
    get topic_path(@topic)
    assert_select "article .inline-photo img, article .post-photos img", 0
    assert_select "article .inline-photo a[href=?]", @inline_url, text: "Photo · Waves <and> rocks"
    assert_select "article .post-photos a[href=?]", @other_url, text: "Photo · Evening sky"
    assert_select "script[src*='youtube']"
    assert_select "article .signature span", text: SIGNATURE
    assert_select "article aside img[src=?]", @avatar_url

    update_reader(show_images: "1", show_videos: "0")
    get topic_path(@topic)
    assert_select "script[src*='youtube'], iframe, .video-link", 0
    assert_select "article .body a[href=?]", VIDEO, text: VIDEO
    assert_select "article .inline-photo img[src=?]", @inline_url
    assert_select "article .post-photos img[src=?]", @other_url

    update_reader(show_images: "0", show_signatures: "0", show_avatars: "0")
    get topic_path(@topic)
    assert_hidden_media
    assert_select "article .body a[href=?]", VIDEO
    assert_select ".account summary svg.members"
    assert_select ".account summary .pixel", 0
    get @inline_url
    assert_response :ok
    assert_equal "image/jpeg", response.media_type

    guest = open_session
    guest.get topic_path(@topic)
    guest.assert_select "article aside img[src=?]", @avatar_url
    guest.assert_select "article .inline-photo img[src=?]", @inline_url
    guest.assert_select "script[src*='youtube']"
    guest.assert_select "article .signature span", text: SIGNATURE
    assert_equal FIELDS.index_with(true).stringify_keys, @author.reload.slice(*FIELDS)
    update_reader(FIELDS.index_with("1"))
    get topic_path(@topic)
    assert_visible_media
    assert_equal "North coast\n#{@marker}\n#{VIDEO}", @entry.reload.body
  end

  test "hidden avatars and signatures stay out of topic, directory, account menu and profile HTML" do
    sign_in(@reader)
    update_reader(show_avatars: "0", show_signatures: "0", locale: "es-ES")
    [root_path, forum_path(@forum), members_path, member_path(@author), member_path(@reader), edit_profile_path].each do |url|
      assert_no_queries_match(/FROM "avatars"/) { get url }
      assert_response :ok
      assert_select ".member-photo, .profile-signature, .pixel.blue", 0
      refute_includes response.body, @avatar_url
      refute_includes response.body, SIGNATURE
      assert_select ".account summary svg.members"
    end
    assert_select "label[for=member_show_images]", text: /Mostrar fotos/
    assert_select "label[for=member_show_videos]", text: /Mostrar reproductores/
    assert_select "label[for=member_show_signatures]", text: /Mostrar firmas/
    assert_select "label[for=member_show_avatars]", text: /Mostrar avatares/
    assert_select "#member_show_avatars[checked], #member_show_signatures[checked]", 0
    update_reader(show_images: "0")
    get topic_path(@topic)
    assert_select "article .inline-photo a[href=?]", @inline_url, text: "Foto · Waves <and> rocks"
    update_reader(show_signatures: "1")
    get member_path(@author)
    assert_select ".profile-signature p", text: SIGNATURE
    assert_select ".member-photo", 0
  end

  test "image and player controls apply to all inline formats, print, original editor and live previews" do
    sign_in(@author)
    update_reader(FIELDS.index_with("0"))
    get edit_avatar_path
    assert_select ".avatar-preview a[href=?]", @avatar_url
    assert_select "img.member-photo", 0
    get print_topic_path(@topic, photos: 1)
    assert_response :success
    assert_select "article img, iframe, a[href*='photos=1']", 0
    assert_select "article .inline-photo a[href=?]", @inline_url
    assert_select "article figcaption a[href=?]", @other_url

    PostMarkup::FORMATS.each_key do |format|
      body = "#{@marker}\n#{VIDEO}\n![coast](https://example.test/a.jpg)\n[img]https://example.test/b.jpg[/img]"
      post preview_path, params: { post_id: @entry.id, body: body, markup: format }, as: :json
      assert_response :ok
      fragment = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html"))
      assert_empty fragment.css("img, iframe, script, video")
      assert_equal @inline_url, fragment.at_css(".inline-photo a")["href"]
      assert_equal "Photo · Waves <and> rocks", fragment.at_css(".inline-photo a").text

      patch post_path(@entry), params: { intent: "preview", revision_number: @entry.revision_number, body: body, markup: format }
      assert_response :ok
      assert_select "#preview img, #preview iframe, template img, script[src*='youtube']", 0
      assert_select "#preview .inline-photo a[href=?]", @inline_url
      assert_equal body, css_select("textarea#body").first.text.delete_prefix("\n")
    end
    get topic_path(@topic)
    assert_hidden_media
    assert_select "form[action=?]", @inline_url
    get edit_profile_path
    assert_select "textarea#member_signature", text: SIGNATURE
    assert_select "input[name='member[avatar]']"
    @topic.update!(forum: @forum.category.forums.create!(name: "Staff", access_mode: "staff"))
    get @inline_url
    assert_response :not_found
  end

  test "a page of hidden photos uses one metadata query and no avatar blobs" do
    5.times do |index|
      entry = @topic.posts.create!(member: @author, body: "Side street #{index}")
      PostImage.create!(post: entry, member: @author, alt_text: "Street #{index}", jpeg: "synthetic bytes")
    end
    sign_in(@reader)
    update_reader(FIELDS.index_with("0"))
    assert_no_queries_match(/FROM "avatars"/) do
      assert_queries_match(/FROM "post_images"/, count: 1) { get topic_path(@topic) }
    end
    assert_hidden_media
    assert_select ".post-photos a:not([download])", count: 6
    assert_select ".post-photos a[download]", count: 6
  end

  test "settings persist across sessions, appear in the member download and reset on closure" do
    sign_in(@reader)
    update_reader(show_videos: "0", show_avatars: "0")
    update_reader(locale: "en-GB")
    delete session_path
    sign_in(@reader)
    get topic_path(@topic)
    assert_select "script[src*='youtube'], img.member-photo", 0
    assert_select "article .inline-photo img"
    assert_select "article .signature span", text: SIGNATURE
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :ok
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      profile = JSON.parse(zip.read("profile.json"))
      assert_equal [true, false, true, false], profile.fetch_values(*FIELDS.map(&:to_s))
    end
    AccountClosure.reapply!(@reader, confirmation: @reader.name)
    assert_equal FIELDS.index_with(true).stringify_keys, @reader.reload.slice(*FIELDS)
  end

  private

  def attach(alt)
    PostImage.create!(post: @entry, member: @author, jpeg: "synthetic bytes", alt_text: alt)
  end

  def update_reader(fields)
    patch profile_path, params: { member: fields.merge(id: @author.id), member_id: @author.id }
    assert_response :see_other
  end

  def assert_visible_media
    assert_response :success
    assert_select "article aside img[src=?]", @avatar_url
    assert_select "article .inline-photo img[src=?]", @inline_url
    assert_select "article .post-photos img[src=?]", @other_url
    assert_select "article .signature span", text: SIGNATURE
    assert_select "script[src*='youtube']"
    assert_select "iframe, video", 0
  end

  def assert_hidden_media
    assert_response :success
    assert_select "article img, iframe, video, .member-photo, script[src*='youtube']", 0
    refute_includes response.body, @avatar_url
    refute_includes response.body, SIGNATURE
  end
end
