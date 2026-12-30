require "test_helper"

class BoardSettingsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
  end

  test "only an owner may inspect or change board settings" do
    get admin_board_settings_path
    assert_redirected_to new_session_path
    save_settings(name: "Guest board")
    assert_redirected_to new_session_path
    sign_in(create_member)
    get admin_board_settings_path
    assert_response :forbidden
    save_settings(name: "Member board")
    assert_response :forbidden
    assert_empty BoardSetting.all
  end

  test "defaults require no writes and one save persists each field" do
    sign_in(@owner)
    assert_no_difference "BoardSetting.count" do
      get admin_board_settings_path
      assert_response :success
      assert_select "h1", "Board settings"
      assert_select 'input[name="revision"][value="new"]'
      assert_select "#board_setting_name[value=RubyBoard]"
      assert_select "#board_setting_tagline[value=?]", "Community forums"
      assert_select "#board_setting_topics_per_page[value='30']"
      assert_select "#board_setting_posts_per_page[value='10']"
      assert_select "#board_setting_time_zone option[value=UTC][selected]"
    end
    save_settings(name: "  Club house  ", tagline: "After hours", time_zone: "Madrid",
      announcement: "One\r\nTwo", topics_per_page: "5", posts_per_page: "15", id: 8, lock_version: 99)
    assert_redirected_to admin_board_settings_path
    settings = BoardSetting.sole
    assert_equal 1, settings.id
    assert_equal "Club house", settings.name
    assert_equal "After hours", settings.tagline
    assert_equal "One\nTwo", settings.announcement
    assert_equal "Madrid", settings.time_zone
    assert_equal 5, settings.topics_per_page
    assert_equal 15, settings.posts_per_page
    assert_equal 0, settings.lock_version
    save_settings(announcement: " ", tagline: "")
    assert_redirected_to admin_board_settings_path
    settings = BoardSetting.sole
    assert_empty settings.announcement
    assert_empty settings.tagline
    assert_equal "Club house", settings.name
  end

  test "invalid fields reject the full change and preserve the saved values" do
    sign_in(@owner)
    save_settings(name: "Club house")
    save_settings(name: "Another board", topics_per_page: 0, posts_per_page: "5.5", time_zone: "Out of range")
    assert_response :unprocessable_content
    assert_select ".board-settings [role=alert]", /Time zone/
    assert_select "#board_setting_name[value=?]", "Another board"
    assert_equal "Club house", BoardSetting.current.name
    assert_equal 30, BoardSetting.current.topics_per_page
    assert_equal 10, BoardSetting.current.posts_per_page
  end

  test "stale forms cannot overwrite another owner or create a duplicate record" do
    sign_in(@owner)
    save_settings(name: "Summer club")
    patch admin_board_settings_path, params: { revision: "new", board_setting: { name: "Lost change" } }
    assert_response :conflict
    revision = BoardSetting.current.revision
    save_settings(name: "Winter club")
    patch admin_board_settings_path, params: { revision: revision, board_setting: { name: "Late change" } }
    assert_response :conflict
    assert_select "#board_setting_name[value=?]", "Winter club"
    assert_equal "Winter club", BoardSetting.sole.name
  end

  test "identity is single line and pagination is bounded" do
    {
      name: [" ", "a" * 49, "Heading\r\nBcc: other@example.test", "<b>Forum</b>"],
      tagline: ["x" * 81, "Two\nlines"],
      announcement: ["x" * 1001, "Embedded\u0000null"],
      time_zone: ["", "Mars"],
      topics_per_page: ["", -1, 0, 101, "7x", "5.1"],
      posts_per_page: ["", 0, "hundred", 101]
    }.each do |attribute, values|
      values.each do |value|
        settings = BoardSetting.current
        settings[attribute] = value
        assert_not settings.valid?, "Expected #{attribute} to reject #{value.inspect}"
        assert settings.errors.key?(attribute)
      end
    end
    assert BoardSetting.new(tagline: "", announcement: "", topics_per_page: 100, posts_per_page: 1).valid?
  end

  test "an announcement stays plain text in the form" do
    sign_in(@owner)
    note = "</textarea><script>alert('hi')</script>"
    save_settings(announcement: note)
    assert_redirected_to admin_board_settings_path
    follow_redirect!
    assert_select "#board_setting_announcement", text: note
    assert_select "script", text: /alert\('hi'\)/, count: 0
  end

  private

  def save_settings(attributes)
    patch admin_board_settings_path, params: { revision: BoardSetting.current.revision, board_setting: attributes }
  end
end
