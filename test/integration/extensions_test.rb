require "test_helper"

class ExtensionsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @visitor = create_member
    @other = create_member(name: "Other")
  end

  def upload(slug)
    file = Rack::Test::UploadedFile.new(Rails.root.join("packages", "#{slug}.json"), "application/json")
    post admin_extensions_path, params: { package: file }
  end

  test "only an owner may manage packages, which never run on upload" do
    get admin_extensions_path
    assert_redirected_to new_session_path
    sign_in(@visitor)
    upload("dial-up")
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    get admin_extensions_path
    assert_response :success
    get sample_admin_extensions_path("dial-up")
    assert_equal BoardExtension.sample("dial-up"), response.body
    upload("dial-up")
    assert_redirected_to admin_extensions_path
    theme = BoardExtension.sole
    assert_not theme.active?
    upload("dial-up")
    assert_response :unprocessable_content
    patch admin_extension_path(theme), params: { active: "1" }
    get root_path
    assert_select "html[data-skin=bevel]"
    get board_theme_path(theme)
    assert_equal "text/css", response.media_type
    assert_includes response.body, "--skin-accent:#000080"
    assert_includes response.body, "--skin-note:#35445c"
    @owner.update!(theme: "midnight")
    get root_path
    assert_select "html[data-theme=midnight]:not([data-skin])"
    delete admin_extension_path(theme)
    assert_response :unprocessable_content
    patch admin_extension_path(theme), params: { active: "0" }
    delete admin_extension_path(theme)
    assert_empty BoardExtension.all
  end

  test "manifests cannot include code, arbitrary CSS, remote URLs as colors or unexpected options" do
    theme = JSON.parse(BoardExtension.sample("dial-up"))
    ["}", "null", "[]", "a" * 17000, theme.merge(script: "run").to_json,
      theme.merge("options" => theme["options"].merge("page" => "url(//example.org/a)")).to_json,
      theme.merge("slug" => "../path").to_json, theme.merge("options" => {"component" => "html"}).to_json].each do |data|
      assert_raises(BoardExtension::Invalid) { BoardExtension.install!(data) }
    end
  end

  test "room closes immediately on deactivation and chat respects readers, blocks and removals" do
    room = BoardExtension.install!(BoardExtension.sample("live-chat"))
    room.switch!(true)
    get root_path
    assert_select "[data-room]", count: 0
    get room_lines_path(room)
    assert_redirected_to new_session_path
    sign_in(@visitor)
    get root_path
    assert_select "[data-room]"
    post room_lines_path(room), params: { body: "<script>unsafe()</script>" }, xhr: true
    assert_response :no_content
    line = ChatLine.sole
    get room_lines_path(room)
    assert_select "script", 0
    assert_includes response.body, "&lt;script&gt;"
    post room_lines_path(room), params: { body: line.body }, xhr: true
    assert_response :unprocessable_content
    delete session_path
    sign_in(@other)
    delete room_line_path(room, line)
    assert_response :forbidden
    MessageBlock.create!(member: @visitor, blocked: @other)
    get room_lines_path(room)
    assert_not_includes response.body, "unsafe"
    delete session_path
    sign_in(@owner)
    delete room_line_path(room, line), xhr: true
    assert_response :no_content
    assert_empty ChatLine.all
    post room_lines_path(room), params: { body: "hello" }
    assert_equal 1, ChatLine.count
    room.switch!(false)
    get room_lines_path(room)
    assert_response :not_found
    post room_lines_path(room), params: { body: "oops" }
    assert_response :not_found
    room.remove!
    assert_empty ChatLine.all
  end

  test "category art comes only from the local set" do
    category = Category.create!(name: "Workshop")
    sign_in(@owner)
    patch admin_category_path(category), params: { category: { icon: "tools" } }
    get root_path
    assert_select "summary img[src='/categories/tools.svg']"
    patch admin_category_path(category), params: { category: { icon: "../../s" } }
    assert_response :unprocessable_content
    assert_equal "tools", category.reload.icon
  end

  test "bundled packages can be installed from the panel without a download" do
    sign_in(@owner)
    post admin_extensions_path, params: { sample: "other" }
    assert_response :not_found
    post admin_extensions_path, params: { sample: "live-chat" }
    assert_redirected_to admin_extensions_path
    assert BoardExtension.sole.chat?
    assert_not BoardExtension.sole.active?
  end

  test "notice components render only at their declared hook and never evaluate text" do
    info = JSON.parse(BoardExtension.sample("live-chat"))
    info["options"] = { "component" => "notice", "heading" => "Next meetup", "text" => "6pm at the inn", "hook" => "before_forums" }
    widget = BoardExtension.install!(info.to_json)
    widget.switch!(true)
    get root_path
    assert_select ".board-widget h2", text: "Next meetup"
    assert_select ".board-widget p", text: "6pm at the inn"
    assert_select "[data-room]", count: 0
    sign_in(@visitor)
    get room_lines_path(widget)
    assert_response :not_found
  end

  test "a second theme replaces the first and chat cannot bypass board controls" do
    first = BoardExtension.install!(BoardExtension.sample("dial-up"))
    second = BoardExtension.install!(BoardExtension.sample("dial-up").sub("dial-up", "another"))
    first.switch!(true)
    second.switch!(true)
    assert_equal second, BoardExtension.enabled.sole
    room = BoardExtension.install!(BoardExtension.sample("live-chat"))
    room.switch!(true)
    sign_in(@visitor)
    BoardSetting.current.update!(read_only: true)
    post room_lines_path(room), params: { body: "test" }, xhr: true
    assert_response :unprocessable_content
    BoardSetting.current.update!(read_only: false, review_first_post: true)
    post room_lines_path(room), params: { body: "test" }, xhr: true
    assert_response :unprocessable_content
    assert_empty ChatLine.all
  end
end
