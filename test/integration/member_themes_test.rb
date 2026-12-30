require "test_helper"

class MemberThemesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member
    @classic = BoardExtension.install!(BoardExtension.sample("common-room"))
    @spare = BoardExtension.install!(BoardExtension.sample("vinyl"))
    @classic.switch!(true)
    @key = @spare.preference_key
    art = @spare.theme_images.first
    @image = theme_image_path(@spare, art.slot, art.digest)
  end

  test "only an offered design can be selected and only signed-in members can fetch it" do
    sign_in(@reader)
    patch offer_admin_extension_path(@spare), params: { offer: "1", revision: @spare.revision }
    assert_not @spare.reload.offered?
    get edit_profile_path
    assert_select "#member_theme option", count: 3
    patch profile_path, params: { member: { theme: @key } }
    assert_response :unprocessable_content
    assert_equal "classic", @reader.reload.theme
    get @image
    assert_response :not_found

    @spare.offer!(true, revision: @spare.revision)
    get edit_profile_path
    assert_select "#member_theme option[value=?]", @key, text: @spare.name
    patch profile_path, params: { member: { theme: @key } }
    assert_redirected_to @reader
    get root_path
    assert_select "html[data-skin=journal]"
    get @image
    assert_response :success
    etag = response.headers["ETag"]
    assert etag
    get board_theme_path(@spare)
    assert_response :success
    delete session_path
    get root_path
    assert_select "html[data-skin=club]"
    get @image, headers: { "If-None-Match" => etag }
    assert_response :not_found
    get board_theme_path(@spare)
    assert_response :not_found
    sign_in(@owner)
    get root_path
    assert_select "html[data-skin=club]"
    get admin_extensions_path
    assert_select ".extension-offered", count: 1
    assert_select "small", text: "1 member chose this theme."
  end

  test "withdrawing a theme clears the old preference, leaves the board default and closes stale requests" do
    sign_in(@owner)
    old_revision = @spare.revision
    patch offer_admin_extension_path(@spare), params: { offer: "1", revision: old_revision }
    assert_response :see_other
    assert @spare.reload.offered?
    @reader.update!(theme: @key)
    assert_raises(BoardExtension::Invalid) { @spare.remove! }
    assert_raises(BoardExtension::Invalid) { ExtensionReplacement.new(@spare, BoardExtension.sample("vinyl")) }
    assert_not @spare.copy!.offered?
    get edit_admin_extension_path(@spare)
    assert_select "button[name=after_save]", count: 0
    patch offer_admin_extension_path(@spare), params: { offer: "0", revision: old_revision }
    assert_response :unprocessable_content
    assert_equal @key, @reader.reload.theme
    patch offer_admin_extension_path(@spare), params: { offer: "0", revision: @spare.reload.revision }
    assert_equal "classic", @reader.reload.theme
    assert_not @spare.reload.live?
    assert @classic.reload.active?
    @spare.offer!(true, revision: @spare.revision)
    assert_equal "classic", @reader.reload.theme
    @spare.switch!(true)
    @classic.reload.switch!(true)
    assert @spare.reload.offered?
    assert_not @spare.active?
  end

  test "a plugin and a private theme cannot be smuggled into the profile menu" do
    plugin = BoardExtension.install!(BoardExtension.sample("live-chat"))
    assert_raises(BoardExtension::Invalid) { plugin.offer!(true, revision: plugin.revision) }
    [plugin.preference_key, @classic.preference_key, @key, "theme-99abc", "theme-0", "theme-#{'9' * 40}"].each do |value|
      assert_not @reader.update(theme: value)
      @reader.reload
    end
  end

  test "the directory never shows the latest post or counts for a hidden board" do
    club = Category.create!(name: "Club")
    public_room = club.forums.create!(name: "Lounge")
    private_room = club.forums.create!(name: "Committee", access_mode: "members")
    public_room.start_topic(@reader, "Radio", "I built an aerial")
    private_room.start_topic(@reader, "Committee plans", "Private notes")
    get root_path
    assert_select ".club-head .club-key"
    assert_select ".directory-forum", count: 1
    assert_select ".directory-reply", text: "Radio"
    assert_select ".directory-numbers", text: /1 topic\s*1 post/
    assert_not_includes response.body, "Committee"
    sign_in(@reader)
    get root_path
    assert_select ".directory-forum", count: 2
    assert_select ".directory-reply", text: "Committee plans"
    assert_select ".club-head .account"
  end
end
