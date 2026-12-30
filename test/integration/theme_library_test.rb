require "test_helper"

class ThemeLibraryTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @visitor = create_member
  end

  test "every bundled pack installs inactive and exports an installable copy" do
    BoardExtension::SAMPLES.each_key do |slug|
      pack = install(slug)
      assert_not pack.active?, slug
      assert_equal slug, pack.slug
      assert pack.valid_options?
      format, bytes = ExtensionPackage.download(pack)
      restored = ExtensionPackage.new(bytes)
      assert_equal pack.manifest, restored.manifest
      assert_equal pack.theme_images.pluck(:slot).sort, restored.images.keys.sort
      assert_equal (restored.images.empty? ? "json" : "zip"), format
      assert_operator bytes.bytesize, :<=, ExtensionPackage::MAX_SIZE
    end
  end

  test "preview, artwork, editing, copy and download of disabled packages belong to owners" do
    sign_in(@owner)
    post admin_extensions_path, params: { package: upload("packages/tactical.zip", "application/zip") }
    assert_redirected_to admin_extensions_path
    theme = BoardExtension.sole
    picture = theme.theme_images.find_by!(slot: "banner")
    image = theme_image_path(theme, picture.slot, picture.digest)
    assert_equal "image/jpeg", picture.content_type
    assert_operator picture.data.bytesize, :<, 500.kilobytes
    get preview_admin_extension_path(theme)
    assert_select "html[data-skin=compact][data-theme=midnight]"
    assert_select ".package-preview"
    get root_path
    assert_select "html[data-skin]", count: 0
    get board_theme_path(theme)
    assert_includes response.body, image
    get image
    assert_equal picture.data, response.body.b
    assert_equal picture.content_type, response.media_type
    assert_includes response.headers["Cache-Control"], "no-store"
    get download_admin_extension_path(theme)
    assert_equal "application/zip", response.media_type
    assert_equal theme.manifest, ExtensionPackage.new(response.body).manifest
    delete session_path
    get image
    assert_response :not_found
    sign_in(@visitor)
    get board_theme_path(theme)
    assert_response :not_found
    get image
    assert_response :not_found
    [preview_admin_extension_path(theme), download_admin_extension_path(theme), edit_admin_extension_path(theme)].each do |url|
      get url
      assert_response :forbidden
    end
    assert_no_difference "BoardExtension.count" do
      post copy_admin_extension_path(theme)
      assert_response :forbidden
    end
    patch configure_admin_extension_path(theme), params: { revision: theme.revision, extension_settings: { name: "Changed" } }
    assert_response :forbidden

    theme.switch!(true)
    get image
    assert_response :success
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_equal "image/jpeg", response.media_type
    assert_includes response.headers["Cache-Control"], "private"
    etag = response.headers["ETag"]
    assert_predicate etag, :present?
    get image, headers: { "If-None-Match": etag }
    assert_response :not_modified
    @visitor.update!(theme: "blue")
    get root_path
    assert_select "html[data-theme=classic]:not([data-skin])"
    theme.switch!(false)
    get image, headers: { "If-None-Match": etag }
    assert_response :not_found
  end

  test "the editor adds and removes artwork, preserves edits on input error and rejects stale revisions" do
    sign_in(@owner)
    theme = install("press")
    original = theme.revision
    patch configure_admin_extension_path(theme), params: {
      revision: original, extension_settings: { name: "Printing club", link: "#832025" },
      artwork: { logo: png, background: png, read: png, unread: png, banner: png }
    }
    assert_redirected_to edit_admin_extension_path(theme)
    theme.reload
    assert_equal "Printing club", theme.name
    assert_not_equal original, theme.revision
    assert_equal 5, theme.theme_images.count
    assert_equal BoardUsage.new.artwork, theme.theme_images.sum("length(data)")
    get board_theme_path(theme)
    theme.theme_images.each do |pic|
      assert_includes response.body, theme_image_path(theme, pic.slot, pic.digest)
      assert_equal "image/png", pic.content_type
      assert_equal Digest::SHA256.hexdigest(pic.data), pic.digest
      assert pic.data.unpack("@16NN").zip(ThemeImage::SIZES.fetch(pic.slot)).all? { |actual, max| actual <= max }
    end
    patch configure_admin_extension_path(theme), params: {
      revision: original, extension_settings: { name: "Stale name" }, remove: ["read"]
    }
    assert_response :unprocessable_content
    assert_select 'input[name="extension_settings[name]"][value="Printing club"]'
    assert_equal 5, theme.theme_images.count
    patch configure_admin_extension_path(theme), params: {
      revision: theme.revision, extension_settings: { name: "Keep my input", link: "#ffffff" }
    }
    assert_response :unprocessable_content
    assert_select 'input[name="extension_settings[name]"][value="Keep my input"]'
    assert_equal "Printing club", theme.reload.name
    patch configure_admin_extension_path(theme), params: {
      revision: theme.revision, extension_settings: { name: "Unused" }, artwork: { logo: png }, remove: ["logo"]
    }
    assert_response :unprocessable_content
    assert_equal 5, theme.theme_images.count
    patch configure_admin_extension_path(theme), params: {
      revision: theme.revision, extension_settings: { name: "Printed" }, remove: ThemeImage::SLOTS
    }
    assert_redirected_to edit_admin_extension_path(theme)
    assert_equal 0, ThemeImage.count
    get download_admin_extension_path(theme)
    assert_equal "application/json", response.media_type
    assert_equal "Printed", JSON.parse(response.body)["name"]
  end

  test "editing an independent copy does not disturb the active design and room history stays behind" do
    sign_in(@owner)
    theme = install("vinyl")
    theme.switch!(true)
    post copy_admin_extension_path(theme)
    copy = BoardExtension.find_by!(slug: "vinyl-copy")
    assert_redirected_to edit_admin_extension_path(copy)
    assert_equal I18n.t!("extensions.copied"), flash[:notice]
    assert_not copy.active?
    assert_equal theme.theme_images.order(:slot).pluck(:digest), copy.theme_images.order(:slot).pluck(:digest)
    assert_equal "vinyl-copy-2", copy.copy!.slug
    copy.configure!(settings: { "name" => "Saturday" }, revision: copy.revision, artwork: {}, remove: ["banner"])
    assert_equal "The Crate", theme.reload.name
    assert theme.theme_images.exists?(slot: "banner")
    assert_equal 2, copy.theme_images.count
    assert_equal theme, BoardExtension.enabled.sole
    assert_difference "ThemeImage.count", -2 do
      copy.remove!
    end
    room = install("live-chat")
    room.switch!(true)
    room.chat_lines.create!(member: @visitor, body: "Yesterday")
    post copy_admin_extension_path(room)
    other = BoardExtension.find_by!(slug: "live-chat-copy")
    assert_redirected_to edit_admin_extension_path(other)
    assert_equal I18n.t!("extensions.copied_room"), flash[:notice]
    assert_empty other.chat_lines
    assert_not other.active?
    assert room.reload.active?
  end

  test "an owner can enter a hex colour and save straight into a private preview" do
    theme = install("press")
    sign_in(@owner)
    get edit_admin_extension_path(theme)
    assert_select "input[name=?][type=text][required]", "extension_settings[link]"
    assert_select "input[type=color][hidden]", count: 7
    assert_select "button[name=after_save][value=preview]"
    patch configure_admin_extension_path(theme), params: {
      revision: theme.revision, extension_settings: { link: "#183950" }, after_save: "preview"
    }
    assert_redirected_to preview_admin_extension_path(theme)
    follow_redirect!
    assert_select ".package-preview"
    assert_equal "#183950", theme.reload.options.fetch("link")
    refute theme.active?
    theme.switch!(true)
    get edit_admin_extension_path(theme)
    assert_select "button[name=after_save]", count: 0
  end

  test "media limits roll back both the package and its artwork on failure" do
    previous = ENV["RUBYBOARD_MEDIA_MIB"]
    ENV["RUBYBOARD_MEDIA_MIB"] = "1"
    theme = install("vinyl")
    # JPEG encoders vary by platform. Fill up to the last complete copy.
    size = theme.theme_images.sum("length(data)")
    assert_operator size, :>, 0
    ((MediaBudget.limit - MediaBudget.used) / size).times { theme.copy! }
    before = BoardUsage.new.media
    assert_operator before, :<=, MediaBudget.limit
    assert_no_difference ["BoardExtension.count", "ThemeImage.count"] do
      assert_raises(BoardExtension::Invalid) { theme.copy! }
      assert_raises(BoardExtension::Invalid) { install("vinyl") }
    end
    assert_equal before, BoardUsage.new.media
  ensure
    ENV["RUBYBOARD_MEDIA_MIB"] = previous
  end

  private

  def install(slug) = BoardExtension.install!(BoardExtension.sample(slug))
  def upload(path, type) = Rack::Test::UploadedFile.new(Rails.root.join(path), type)
  def png = upload("test/fixtures/files/landscape.png", "image/png")
end
