require "test_helper"

class ServerAddonsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member
    @public = Category.create!(name: "Clubs").forums.create!(name: "Public")
  end

  test "a normal upload cannot select a server component or acquire a template by slug" do
    manifest = Rails.root.join("addons/pinboard/manifest.json").binread
    assert_raises(BoardExtension::Invalid) { BoardExtension.install!(manifest) }

    theme = BoardExtension.install!(Rails.root.join("addons/harbour/manifest.json").binread)
    assert_nil theme.server_addon
    theme.switch!(true)
    get root_path
    assert_response :success
    assert_select ".harbour-mast", count: 0
    assert_not_includes response.body, "/harbour/"
  end

  test "only an explicitly loaded module can be installed" do
    sign_in(@owner)
    post admin_extensions_path, params: { addon: "not-installed" }
    assert_response :not_found
    assert_empty BoardExtension.all
  end

  if Rubyboard::Addons["pinboard"] && Rubyboard::Addons["harbour"]
    test "one server installation supplies a gated route, panel and forum link" do
      @public.start_topic(@reader, "Board picnic", "Bring a picnic.").update!(pinned: true)
      staff = @public.category.forums.create!(name: "Owners", access_mode: "staff")
      staff.start_topic(@owner, "Private log", "Check the mail.").update!(pinned: true)
      get addon_pinboard_topics_path
      assert_response :not_found
      sign_in(@reader)
      post admin_extensions_path, params: { addon: "pinboard" }
      assert_response :forbidden
      delete session_path
      sign_in(@owner)
      get admin_extensions_path
      assert_select "#server-addons", /Pinboard/
      post admin_extensions_path, params: { addon: "pinboard" }
      plugin = BoardExtension.find_by!(server_key: "pinboard")
      assert_not plugin.active?
      get addon_pinboard_topics_path
      assert_response :not_found
      patch admin_extension_path(plugin), params: { active: "1" }
      assert_response :see_other
      get edit_admin_extension_path(plugin)
      assert_select ".package-copy", count: 0
      get download_admin_extension_path(plugin)
      assert_response :not_found
      get admin_extension_replacement_path(plugin)
      assert_response :not_found
      delete session_path
      get root_path
      assert_response :success
      assert_select ".pinboard-list a", text: "Board picnic"
      assert_not_includes response.body, "Private log"
      get forum_path(@public)
      assert_select ".pinboard-forum a"
      get addon_pinboard_topics_path(forum: staff.id)
      assert_response :not_found
      get addon_pinboard_topics_path
      assert_response :success
      assert_select ".pinboard-list", /Board picnic/
      assert_not_includes response.body, "Private log"
      plugin.reload.configure!(settings: { "audience" => "members" }, artwork: {}, remove: [], revision: plugin.revision)
      get addon_pinboard_topics_path
      assert_response :not_found
      get root_path
      assert_select ".pinboard-list", count: 0
      sign_in(@reader)
      get addon_pinboard_topics_path
      assert_response :success
      plugin.switch!(false)
      get addon_pinboard_topics_path
      assert_response :not_found
    end

    test "previews and personal choices never replace another reader's templates" do
      theme = BoardExtension.install_addon!("harbour")
      sign_in(@owner)
      get preview_admin_extension_path(theme)
      assert_response :success
      assert_select ".harbour-mast"
      assert_select ".sea-log"
      assert_select 'link[href*="harbour/style"]'
      assert_not theme.reload.active?
      get root_path
      assert_select ".harbour-mast", count: 0
      theme.offer!(true, revision: theme.revision)
      @owner.update!(theme: theme.preference_key)
      get root_path
      assert_select ".harbour-mast"
      get admin_extensions_path
      assert_select ".harbour-mast", count: 0
      assert_select 'link[href*="harbour/style"]', count: 0
      delete session_path
      get root_path
      assert_select ".harbour-mast", count: 0
      theme.switch!(true)
      get root_path
      assert_select ".harbour-mast"
      get new_session_path
      assert_select ".harbour-mast", count: 0
      assert_raises(BoardExtension::Invalid) { theme.copy! }
      assert_raises(BoardExtension::Invalid) { ExtensionReplacement.new(theme, BoardExtension.sample("dial-up")) }
    end
  end
end
