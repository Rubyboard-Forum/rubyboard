require "test_helper"

class ImportedSiteSettingsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @member = create_member(name: "Reader")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    ImportReference.create!(source: "river", kind: "forum", original_id: 1, local_id: @forum.id)
    @original = {
      "name" => "Riverside club", "tagline" => "Community forums", "announcement" => "Meeting\n<script>plain text</script>",
      "topics_per_page" => 300, "posts_per_page" => 15, "offset" => 345, "dst" => 0
    }
    @source = ImportedSiteSetting.create!(source: "river", engine: "phpbb30", fields: @original)
    @other = ImportedSiteSetting.create!(source: "coast", engine: "phpbb33", fields: { "name" => "Coastal board", "zone" => "Europe/Paris" })
    @path = admin_imported_site_setting_path(@source.source)
  end

  test "only owners can inspect or adopt source settings even when a member can moderate an imported forum" do
    get @path
    assert_redirected_to new_session_path
    patch @path, params: { revision: "new", keys: ["name"] }
    assert_redirected_to new_session_path
    group = Group.create!(name: "Forum stewards")
    group.members << @member
    @forum.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true, can_moderate: true)
    sign_in(@member)
    get @path
    assert_response :forbidden
    assert_not_includes response.body, "Riverside club"
    patch @path, params: { revision: "new", keys: ["name"] }
    assert_response :forbidden
    assert_empty BoardSetting.all
  end

  test "audit and board settings links open source-specific review with proposed changes unchecked" do
    sign_in(@owner)
    get admin_import_audit_path("river")
    assert_select "a[href=?]", @path, text: "Review imported site settings"
    get admin_board_settings_path
    assert_select "a[href=?]", @path, text: "river"
    assert_select "a[href=?]", admin_imported_site_setting_path("coast"), text: "coast"

    assert_no_difference "BoardSetting.count" do
      get @path
      assert_response :success
      assert_select "h1", "Review imported site settings"
      assert_select "a[href=?]", admin_import_audit_path("river")
      assert_select "input[name=revision][value=new]"
      assert_select ".site-setting-row", count: 6
      assert_select "#site-setting-name dd", text: "Riverside club"
      assert_select "#site-setting-name dd", text: "RubyBoard"
      assert_select "#site-setting-topics_per_page dd", text: "300"
      assert_select "#site-setting-topics_per_page .site-setting-note", /outside the supported range/
      assert_select "#site-setting-tagline .site-setting-note", /Already matches/
      assert_select "#site-setting-time_zone dd", /UTC\+05:45 · Daylight saving off/
      assert_select "#site-setting-time_zone .site-setting-proposal", /UTC\+05:45/
      assert_select "#adopt-time_zone[aria-describedby=site-zone-hint]"
      assert_select "#site-zone-hint", /UTC\+05:45 all year/
      assert_select "input[name='keys[]'][checked]", count: 0
      assert_equal %w[announcement name posts_per_page time_zone], css_select("input[name='keys[]']").map { |input| input["value"] }.sort
      assert_not_includes response.body, "Coastal board"
      assert_includes response.body, "&lt;script&gt;plain text&lt;/script&gt;"
      assert_select "script", text: /plain text/, count: 0
      assert_includes response.headers["Cache-Control"], "no-store"
    end
    get admin_imported_site_setting_path("missing")
    assert_response :not_found
    get admin_imported_site_setting_path("coast")
    assert_response :success
    assert_select "#site-setting-name dd", text: "Coastal board"
    assert_select "#site-zone-hint", count: 0
    assert_select "#site-setting-tagline .site-setting-note", /did not supply/
    assert_select "a[href=?]", admin_import_audit_path("coast"), count: 0
  end

  test "adoption changes only explicitly selected public settings and preserves original evidence and subsequent zone edits" do
    sign_in(@owner)
    assert_difference "BoardSetting.count", 1 do
      patch @path, params: { revision: "new", keys: %w[name time_zone], board_setting: { read_only: true, name: "Tampered" } }
      assert_redirected_to @path
    end
    settings = BoardSetting.sole
    assert_equal "Riverside club", settings.name
    assert_equal "UTC+05:45", settings.time_zone
    assert_equal "Community forums", settings.tagline
    assert_equal "", settings.announcement
    assert_equal 30, settings.topics_per_page
    assert_equal 10, settings.posts_per_page
    assert_not settings.read_only?
    assert_equal @original, @source.reload.fields
    follow_redirect!
    assert_select "#adopt-name", count: 0
    assert_select "#adopt-time_zone", count: 0
    assert_select "#adopt-announcement", count: 1
    assert_select "#adopt-posts_per_page", count: 1
    assert_select "input[name='keys[]'][checked]", count: 0

    get admin_board_settings_path
    assert_select "#board_setting_time_zone option[value=?][selected]", "UTC+05:45"
    assert_select "#zone-hint", /UTC\+05:45 all year/
    patch admin_board_settings_path, params: { revision: BoardSetting.current.revision, board_setting: { time_zone: "UTC+05:45", name: "Local name" } }
    assert_redirected_to admin_board_settings_path
    assert_equal "UTC+05:45", BoardSetting.sole.time_zone
    assert_equal "Local name", BoardSetting.sole.name
    assert_equal @original, @source.reload.fields
  end

  test "malformed, empty, unsupported, equal, duplicate and private selections never partially apply" do
    sign_in(@owner)
    [nil, "name", { name: "name" }, ["name", "name"], ["name", "topics_per_page"], ["name", "tagline"],
      ["name", "abuse_contact_email"], ["name", "read_only"], ["name", "review_first_post"]].each do |keys|
      assert_no_difference "BoardSetting.count" do
        patch @path, params: { revision: "new", keys: keys }
        assert_response :unprocessable_content
        assert_select "#submission-error[role=alert][autofocus]", /Choose one or more available differences/
        assert_select "input[name='keys[]'][checked]", count: 0
      end
    end
    assert_empty BoardSetting.all
    assert_equal @original, @source.reload.fields
  end

  test "stale adoption refreshes the comparison and demands a new explicit selection" do
    sign_in(@owner)
    get @path
    assert_select "input[name=revision][value=new]"
    current = BoardSetting.create!(id: 1, name: "Changed by another owner", posts_per_page: 25, read_only: true)
    patch @path, params: { revision: "new", keys: ["name"] }
    assert_response :conflict
    assert_select "#submission-error[role=alert][autofocus]", /settings changed/
    assert_select "#site-setting-name dd", text: "Changed by another owner"
    assert_select "input[name=revision][value=?]", current.revision
    assert_select "input[name='keys[]'][checked]", count: 0
    assert_equal "Changed by another owner", current.reload.name
    patch @path, params: { revision: current.revision, keys: ["posts_per_page"] }
    assert_redirected_to @path
    assert_equal "Changed by another owner", current.reload.name
    assert_equal 15, current.posts_per_page
    assert current.read_only?
  end

  test "localized review shows no adoption action when every source value matches" do
    @owner.update!(locale: "es-ES")
    ImportedSiteSetting.create!(source: "matching", engine: "rubyboard", fields: { "name" => "RubyBoard", "zone" => "UTC" })
    sign_in(@owner)
    get admin_imported_site_setting_path("matching")
    assert_response :success
    assert_select "h1", "Revisar la configuración importada del foro"
    assert_select ".acp-index summary", "Panel de control"
    assert_select "#site-zone-hint", count: 0
    assert_select "input[name='keys[]']", count: 0
    assert_select "input[type=submit][value='Adoptar las opciones seleccionadas']", count: 0
    assert_select ".notice", /no contiene diferencias/
    assert_select ".translation_missing", count: 0
  end
end
