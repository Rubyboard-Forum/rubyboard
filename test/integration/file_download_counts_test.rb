require "test_helper"

class FileDownloadCountsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @author = create_member(name: "Writer")
    @reader = create_member(name: "Reader")
    @outsider = create_member(name: "Outsider")
    @forum = Category.create!(name: "Club").forums.create!(name: "Trips", access_mode: "public")
    @topic = @forum.start_topic(@author, "Summer", "Field notes")
    @post = @topic.posts.sole
    @bytes = "Synthetic field notes\x00\xff".b
  end

  test "only a successful reader download increments released post attachments without bumping the post or changing review tokens" do
    file = PostAttachment.hold!(@post, "Field notes.txt", @bytes, download_count: 94_217)
    url = post_attachment_path(@post, file)
    get url
    assert_response :not_found
    assert_equal 94_217, file.reload.download_count
    sign_in(@owner)
    post inspect_file_admin_attachment_path(file)
    assert_response :success
    assert_equal 94_217, file.reload.download_count
    file.review!(@owner, token: file.review_token, release: true)
    version, modified = file.reload.values_at(:lock_version, :updated_at)
    token = file.review_token
    topic_modified = @topic.reload.updated_at
    post_modified = @post.reload.updated_at

    delete session_path
    get topic_path(@topic)
    assert_select ".post-attachments li", /94,217 downloads/
    assert_equal 94_217, file.reload.download_count
    get url
    assert_response :success
    assert_equal @bytes, response.body.b
    assert_equal 94_218, file.reload.download_count
    assert_equal version, file.lock_version
    assert_equal modified, file.updated_at
    assert_equal topic_modified, @topic.reload.updated_at
    assert_equal post_modified, @post.reload.updated_at
    head url
    assert_response :success
    prefetch(url)
    assert_equal 94_218, file.reload.download_count
    BoardSetting.current.update!(read_only: true)
    get url
    assert_response :success
    assert_equal 94_218, file.reload.download_count
    BoardSetting.current.update!(read_only: false)
    file.review!(@owner, token: token, release: false)
    get url
    assert_response :not_found
    assert_equal 94_218, file.reload.download_count
    file.review!(@owner, token: file.review_token, release: true)
    @forum.update!(access_mode: "staff")
    get url
    assert_response :not_found
    assert_equal 94_218, file.reload.download_count
  end

  test "corrupt and saturated file counters remain unchanged" do
    file = PostAttachment.hold!(@post, "Field notes.txt", @bytes, download_count: 2**63 - 1)
    file.update!(released_at: Time.current)
    url = post_attachment_path(@post, file)
    get url
    assert_response :success
    assert_equal 2**63 - 1, file.reload.download_count
    file.update_column(:download_count, 17)
    PostAttachment.where(id: file.id).update_all(payload: "damaged bytes".b)
    get url
    assert_response :not_found
    assert_equal 17, file.reload.download_count
  end

  test "attached and inline photos have explicit download actions and the ordinary image requests remain non-counting" do
    jpeg = "\xff\xd8synthetic jpeg".b
    image = PostImage.create!(post: @post, member: @author, alt_text: "A lake", jpeg: jpeg)
    placed = PostImage.create!(post: @post, member: @author, alt_text: "Blue sky", jpeg: jpeg, download_count: 4_290_000_000)
    @post.update!(body: "Field notes\n{{photo:#{placed.id}}}")
    open_url = post_image_path(@post, image)
    download_url = post_image_path(@post, image, download: "1")
    inline_url = post_image_path(@post, placed, download: "1")
    get topic_path(@topic)
    assert_select ".post-photos img[src=?]", open_url
    assert_select ".post-photos .photo-download", /0 downloads/
    assert_select ".post-photos a[download][href=?][aria-label=?]", download_url, "Download photo · A lake"
    assert_select ".inline-photo a[download][href=?]", inline_url
    assert_select ".inline-photo .photo-download", /4,290,000,000 downloads/
    get open_url
    assert_response :success
    assert_includes response.headers["Content-Disposition"], "inline"
    assert_equal 0, image.reload.download_count
    head download_url
    assert_response :success
    prefetch(download_url)
    assert_equal 0, image.reload.download_count
    updated_at = image.updated_at
    get download_url
    assert_response :success
    assert_includes response.headers["Content-Disposition"], "attachment"
    assert_equal jpeg, response.body.b
    assert_equal 1, image.reload.download_count
    assert_equal updated_at, image.updated_at
    get inline_url
    assert_response :success
    assert_equal 4_290_000_001, placed.reload.download_count
    @reader.update!(locale: "es-ES", show_images: false)
    sign_in(@reader)
    get topic_path(@topic)
    assert_select ".post-photos a[href=?]", open_url, text: "Foto · A lake"
    assert_select ".post-photos .photo-download", /1 descarga/
    assert_select ".inline-photo .photo-download", /4,290,000,001 descargas/
    assert_select ".post-photos a[href=?]", download_url, text: "Descargar foto"
    assert_select ".post-photos img, .inline-photo img", count: 0
    BoardSetting.current.update!(read_only: true)
    get download_url
    assert_response :success
    assert_equal 1, image.reload.download_count
    BoardSetting.current.update!(read_only: false)
    @forum.update!(access_mode: "staff")
    get download_url
    assert_response :not_found
    assert_equal 1, image.reload.download_count
  end

  test "a second click serves the bytes without counting again or setting a tracking cookie" do
    file = released_file
    url = post_attachment_path(@post, file)
    click = { "Sec-Fetch-Mode" => "navigate", "Sec-Fetch-Dest" => "empty", "Sec-Fetch-Site" => "same-origin" }
    keys = []
    observe = ->(*args) { keys << args.last[:key] if args.last[:key].to_s.start_with?("file-download:") }
    ActiveSupport::Notifications.subscribed(observe, "cache_write.active_support") do
      2.times do
        get url, headers: click
        assert_response :ok
        assert_equal @bytes, response.body.b
        assert_nil response.headers["Set-Cookie"]
      end
    end
    assert_match(/\Afile-download:[a-f0-9]{64}\z/, keys.uniq.sole)
    assert_equal 1, file.reload.download_count
    travel 61.seconds
    get url, headers: click
    assert_equal 2, file.reload.download_count
    get topic_path(@topic)
    assert_select ".post-attachments li", /Bytes\s*·\s*2 downloads/i
  end

  test "background requests, crawlers, partial and conditional reads do not consume the next click" do
    file = released_file
    url = post_attachment_path(@post, file)
    [{ "Purpose" => "preview" }, { "Sec-Purpose" => "prefetch;prerender" },
      { "X-Moz" => "prefetch" }, { "X-Purpose" => "preview" },
      { "Sec-Fetch-Dest" => "image" }, { "Sec-Fetch-Dest" => "iframe" },
      { "Sec-Fetch-Mode" => "cors" }, { "Sec-Fetch-User" => "?0" },
      { "X-Requested-With" => "XMLHttpRequest" }, { "Range" => "bytes=0-5" },
      { "If-None-Match" => "preview" }, { "User-Agent" => "Googlebot/2.1" },
      { "User-Agent" => "Slackbot-LinkExpanding 1.0" }, { "User-Agent" => "curl/8.1" }].each do |headers|
      get url, headers: headers
      assert_response :ok
      assert_equal 0, file.reload.download_count, headers.inspect
    end
    get url, headers: { "Sec-Fetch-Mode" => "navigate", "Sec-Fetch-Dest" => "document", "Sec-Fetch-User" => "?1" }
    assert_equal 1, file.reload.download_count
  end

  test "a theme preview can inspect the files without changing photo or attachment totals" do
    file = released_file
    photo = PostImage.create!(post: @post, member: @author, alt_text: "Sky", jpeg: "synthetic jpeg".b)
    theme = BoardExtension.start_theme!
    sign_in(@owner)
    get topic_path(@topic, theme_preview: theme.id)
    assert_response :ok
    links = css_select(".post-attachments a[download], .photo-download a[download]").map { |link| link["href"] }
    assert_equal 2, links.size
    links.each do |url|
      assert_includes url, "theme_preview="
      get url
      assert_response :ok
    end
    assert_equal [0, 0], [file.reload.download_count, photo.reload.download_count]
    get post_attachment_path(@post, file)
    2.times { get post_image_path(@post, photo, download: "1") }
    assert_equal [1, 1], [file.reload.download_count, photo.reload.download_count]
  end

  test "only readers with access to the restricted post see its total and each session counts separately" do
    file = released_file
    url = post_attachment_path(@post, file)
    @forum.update!(access_mode: "groups")
    club = Group.create!(name: "Club members")
    club.members << @reader << @author
    @forum.forum_grants.create!(audience: "group", group: club, can_view: true, can_read: true)
    [nil, @outsider].each do |member|
      sign_in(member) if member
      get topic_path(@topic)
      assert_response :not_found
      assert_select ".post-attachments", 0
      get url
      assert_response :not_found
      assert_equal 0, file.reload.download_count
      delete session_path if member
    end
    [@reader, @author].each_with_index do |member, index|
      sign_in(member)
      2.times do
        get url
        assert_response :ok
      end
      assert_equal index + 1, file.reload.download_count
      delete session_path
    end
  end

  test "a frozen board serves the file without starting the click timer" do
    file = released_file
    url = post_attachment_path(@post, file)
    BoardSetting.current.update!(read_only: true)
    get url
    assert_response :ok
    assert_equal 0, file.reload.download_count
    BoardSetting.current.update!(read_only: false)
    get url
    assert_equal 1, file.reload.download_count
  end

  test "private mail and drafts keep only their imported counts" do
    letter = ImportedMessage.create!(sender: @author, sent_copy: true, body: "Camera notes", expires_at: 4.hours.from_now)
    copy = letter.recipients.create!(member: @reader, kept: true, blind: true, opened: false)
    file = ImportedMailFile.hold!(message: letter, name: "Private notes.txt", bytes: @bytes, download_count: 73)
    file.update!(released_at: Time.current)
    draft = Draft.create!(member: @reader, destination: @topic, imported: true, expires_at: 2.hours.from_now,
      body: "Unsent text", subject: "Unsent title", version: SecureRandom.hex(16), submission_key: SecureRandom.uuid)
    draft_file = DraftFile.hold!(draft: draft, name: "Original draft.txt", bytes: @bytes, download_count: 91)
    draft_file.update!(released_at: Time.current)
    mail_url = imported_message_mail_file_path(letter, file)
    draft_url = download_draft_path(draft, file_id: draft_file.id)
    sign_in(@outsider)
    [mail_url, draft_url].each { |url| get url; assert_response :not_found }
    assert_equal 73, file.reload.download_count
    assert_equal 91, draft_file.reload.download_count
    delete session_path
    sign_in(@reader)
    [[file, mail_url, 73], [draft_file, draft_url, 91]].each do |record, url, original|
      updated_at, lock_version = record.values_at(:updated_at, :lock_version)
      head url
      assert_response :success
      prefetch(url)
      assert_equal original, record.reload.download_count
      get url
      assert_response :success
      assert_equal @bytes, response.body.b
      assert_equal original, record.reload.download_count
      assert_equal updated_at, record.updated_at
      assert_equal lock_version, record.lock_version
    end
    assert_not copy.reload.opened?
    get imported_message_path(letter)
    assert_select "a[href=?]", mail_url
    assert_no_match(/73 downloads|download_count/, response.body)
    get draft_path(draft)
    assert_select "a[href=?]", draft_url
    assert_no_match(/91 downloads|download_count/, response.body)
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      rows = zip.find_entry("data.jsonl").get_input_stream.read.lines.map { |line| JSON.parse(line) }
      private_files = rows.select { |row| %w[mail_file draft_file].include?(row["type"]) }
      assert_equal 2, private_files.size
      assert private_files.none? { |row| row.key?("download_count") }
    end
    assert_equal 73, file.reload.download_count
    assert_equal 91, draft_file.reload.download_count
    BoardSetting.current.update!(read_only: true)
    [mail_url, draft_url].each { |url| get url; assert_response :success }
    assert_equal 73, file.reload.download_count
    assert_equal 91, draft_file.reload.download_count
    BoardSetting.current.update!(read_only: false)
    travel 5.hours do
      [mail_url, draft_url].each { |url| get url; assert_response :not_found }
    end
    assert_equal 73, file.reload.download_count
    assert_equal 91, draft_file.reload.download_count
  end

  private

  def released_file
    file = PostAttachment.hold!(@post, "Field notes.txt", @bytes)
    file.update!(released_at: Time.current)
    file
  end

  def prefetch(url)
    get url, headers: { "Sec-Purpose" => "prefetch" }
    assert_response :success
  end
end
