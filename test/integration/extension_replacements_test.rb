require "test_helper"

class ExtensionReplacementsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @visitor = create_member
    @room = BoardExtension.install!(BoardExtension.sample("live-chat"))
    @url = admin_extension_replacement_path(@room)
    @file = JSON.generate(@room.manifest.merge("version" => "2.0.0",
      "options" => @room.options.merge("heading" => "Chat & tea", "lines" => 12)))
  end

  test "an owner can review an update or undo it without losing a private chat" do
    sign_in @owner
    @room.chat_lines.create!(member: @visitor, body: "A private hello")
    old = ExtensionPackage.download(@room).last
    get admin_extensions_path
    assert_select "a[href=?]", @url
    token = review(@url, @file)
    assert_select ".replacement-rows td", "Chat & tea"
    assert_select ".replacement-rows td", "2.0.0"
    assert_not_includes response.body, "A private hello"
    assert_equal "1.0.0", @room.reload.manifest["version"]
    submit(@url, @file, token)
    assert_redirected_to edit_admin_extension_path(@room)
    assert_equal "Chat & tea", @room.reload.options.fetch("heading")
    assert_not @room.active?
    assert_equal 12, @room.options["lines"]
    assert_equal "A private hello", @room.chat_lines.sole.body
    submit(@url, old, review(@url, old))
    assert_redirected_to edit_admin_extension_path(@room)
    assert_equal JSON.parse(old), @room.reload.manifest
    assert_equal @room.id, ChatLine.sole.board_extension_id
  end

  test "a replacement is bound to the reviewed bytes, actor, saved settings and expiry" do
    sign_in @owner
    token = review(@url, @file)
    submit(@url, @file + " ", token)
    assert_response :unprocessable_content
    assert_select "[role=alert]", /changed/
    other = create_member(role: "owner", name: "OtherHost")
    assert_raises(BoardExtension::Invalid) { ExtensionReplacement.new(@room, @file).apply!(other, token) }
    travel 16.minutes do
      submit(@url, @file, token)
      assert_response :unprocessable_content
    end
    @room.configure!(settings: { "name" => "Keep this room" }, revision: @room.revision, remove: [], artwork: {})
    submit(@url, @file, token)
    assert_response :unprocessable_content
    assert_equal "Keep this room", @room.reload.name
    assert_equal "1.0.0", @room.manifest["version"]
  end

  test "visitors, active extensions, different IDs, kinds and components cannot be swapped" do
    sign_in @visitor
    get @url
    assert_response :forbidden
    post @url, params: { package: package(@file) }
    assert_response :forbidden
    delete session_path
    sign_in @owner
    token = review(@url, @file)
    @room.switch!(true)
    submit(@url, @file, token)
    assert_redirected_to admin_extensions_path
    @room.switch!(false)
    [BoardExtension.sample("meetup"), BoardExtension.sample("meetup").sub("meetup", @room.slug),
      BoardExtension.sample("press").sub('"slug": "press"', '"slug": "live-chat"'), "bad"].each do |bad|
      post @url, params: { package: package(bad) }
      assert_response :unprocessable_content
      assert_select "input[name=confirmation]", 0
    end
    assert_equal "chat", @room.reload.component
    assert_equal "1.0.0", @room.manifest["version"]
  end

  test "replacing a theme clears obsolete slots and restores artwork from an earlier ZIP" do
    sign_in @owner
    board = BoardExtension.install!(BoardExtension.sample("tactical"))
    url = admin_extension_replacement_path(board)
    original = ExtensionPackage.download(board).last
    slots = board.theme_images.pluck(:slot).sort
    plain = JSON.generate(board.manifest.merge("version" => "1.9.9"))
    token = review(url, plain)
    assert_select "td", text: "Theme default", count: slots.size
    submit(url, plain, token)
    assert_redirected_to edit_admin_extension_path(board)
    assert_empty board.theme_images.reload
    token = review(url, original)
    previous = ENV["RUBYBOARD_MEDIA_MIB"]
    begin
      ENV["RUBYBOARD_MEDIA_MIB"] = "1"
      other = BoardExtension.install!(BoardExtension.sample("vinyl"))
      available = MediaBudget.limit - MediaBudget.used
      # Fill the last byte independently of the local JPEG codec.
      picture = other.theme_images.first
      picture.update_column(:data, picture.data + "x".b * available)
      assert_equal MediaBudget.limit, MediaBudget.used
      submit(url, original, token)
      assert_response :unprocessable_content
      assert_select "[role=alert]", /media allowance/
    ensure
      ENV["RUBYBOARD_MEDIA_MIB"] = previous
    end
    assert_equal "1.9.9", board.reload.manifest["version"]
    assert_empty board.theme_images
    submit(url, original, token)
    assert_redirected_to edit_admin_extension_path(board)
    assert_equal slots, board.theme_images.reload.pluck(:slot).sort
    assert_not board.reload.active?
  end

  private

  def package(bytes)
    Rack::Test::UploadedFile.new(StringIO.new(bytes.b), "application/octet-stream", true, original_filename: "board.zip")
  end

  def review(url, bytes)
    post url, params: { package: package(bytes) }
    assert_response :success
    assert_select "form[data-preview=false] input[type=file]"
    css_select("input[name=confirmation]").first["value"]
  end

  def submit(url, bytes, token)
    post url, params: { package: package(bytes), confirmation: token }
  end
end
