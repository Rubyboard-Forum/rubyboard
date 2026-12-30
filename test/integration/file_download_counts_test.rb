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

  test "private mail and draft counters are carried privately and never expose another reader's activity" do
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
      assert_equal original + 1, record.reload.download_count
      assert_equal updated_at, record.updated_at
      assert_equal lock_version, record.lock_version
    end
    assert_not copy.reload.opened?
    get imported_message_path(letter)
    assert_select "a[href=?]", mail_url
    assert_no_match(/74 downloads|download_count/, response.body)
    get draft_path(draft)
    assert_select "a[href=?]", draft_url
    assert_no_match(/92 downloads|download_count/, response.body)
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      rows = zip.find_entry("data.jsonl").get_input_stream.read.lines.map { |line| JSON.parse(line) }
      private_files = rows.select { |row| %w[mail_file draft_file].include?(row["type"]) }
      assert_equal 2, private_files.size
      assert private_files.none? { |row| row.key?("download_count") }
    end
    assert_equal 74, file.reload.download_count
    assert_equal 92, draft_file.reload.download_count
    BoardSetting.current.update!(read_only: true)
    [mail_url, draft_url].each { |url| get url; assert_response :success }
    assert_equal 74, file.reload.download_count
    assert_equal 92, draft_file.reload.download_count
    BoardSetting.current.update!(read_only: false)
    travel 5.hours do
      [mail_url, draft_url].each { |url| get url; assert_response :not_found }
    end
    assert_equal 74, file.reload.download_count
    assert_equal 92, draft_file.reload.download_count
  end

  private

  def prefetch(url)
    get url, headers: { "Sec-Purpose" => "prefetch" }
    assert_response :success
  end
end
