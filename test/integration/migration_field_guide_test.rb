require "test_helper"

class MigrationFieldGuideTest < ActionDispatch::IntegrationTest
  test "the field guide and its download are owner only" do
    get fields_admin_transfer_path
    assert_redirected_to new_session_path
    sign_in(create_member(name: "Visitor"))
    get fields_admin_transfer_path
    assert_response :forbidden
    get fields_admin_transfer_path(profile: "mybb18", format: :json)
    assert_response :forbidden
  end

  test "the two move screens lead to the guide and the default shows limited transfers" do
    sign_in(create_member(name: "Host", role: "owner"))
    [admin_transfer_path, guide_admin_transfer_path].each do |url|
      get url
      assert_select "a[href=?]", fields_admin_transfer_path
    end
    get fields_admin_transfer_path
    assert_response :success
    assert_match(/no-store/, response.headers.fetch("Cache-Control"))
    assert_select "#profile option[selected][value=phpbb33]"
    assert_select "#handling option[selected][value=partial]"
    assert_select ".field-guide-rows li .field-guide-handling", text: "Limited transfer"
    get fields_admin_transfer_path(profile: "smf21", handling: "unmapped")
    assert_select ".field-guide-results", text: /Some fields stay behind/
    %w[excluded partial].each do |filter|
      assert_select ".field-guide-results a[href=?]", fields_admin_transfer_path(profile: "smf21", handling: filter)
    end
  end

  test "search matches table, column and note together and keeps the filters across pages" do
    sign_in(create_member(name: "Host", role: "owner"))
    options = { profile: "mybb18", handling: "partial", q: "announcements.MESSAGE private" }
    get fields_admin_transfer_path(**options)
    assert_response :success
    assert_select ".field-guide-rows li", 1
    assert_select ".field-guide-key code", text: "announcements.message"
    assert_select ".field-guide-detail", text: /PRESERVE_COMMUNITY=yes/
    get fields_admin_transfer_path(profile: "smf21", handling: "all", q: "unavailable_test_column")
    assert_response :ok
    assert_select ".field-guide-rows li", 0
    assert_select ".field-guide-results a[href=?]", fields_admin_transfer_path(profile: "smf21", handling: "all")
    get fields_admin_transfer_path(profile: "mybb18", handling: "all", q: "usergroups")
    assert_select ".field-guide-rows li", 25
    first = css_select(".field-guide-key").map(&:text)
    following = css_select(".pages a[rel=next]").first["href"]
    get following
    assert_response :success
    assert_select "#q[value=usergroups]"
    assert_select "#profile option[value=mybb18][selected]"
    assert_empty first & css_select(".field-guide-key").map(&:text)
  end

  test "the download includes every static field and no local values" do
    owner = create_member(name: "SiteOwner", role: "owner")
    sign_in(owner)
    { "phpbb33" => [69, 604], "mybb18" => [75, 823], "smf21" => [75, 529] }.each do |profile, expected|
      get fields_admin_transfer_path(profile: profile, q: "no_results", format: :json)
      assert_response :ok
      assert_match(/attachment/, response.headers["Content-Disposition"])
      assert_match(/no-store/, response.headers["Cache-Control"])
      refute_includes response.body, owner.email
      data = JSON.parse(response.body)
      assert_equal expected, [data.pluck("table").uniq.size, data.size]
      assert_equal data.size, data.pluck("table", "column").uniq.size
      assert_empty data.pluck("handling").uniq - BoardMove::FieldGuide::LABELS.keys.excluding("all")
      data.pluck("source").uniq.excluding("inventory").each do |path|
        assert Rails.root.join(path).file?, path
      end
      assert data.all? { |field| field.fetch("note").present? }
    end
  end

  test "unsupported profile and filter values never select a file" do
    sign_in(create_member(name: "Host", role: "owner"))
    [{ profile: "unknown" }, { handling: "other" }, { q: ["title"] }, { q: "x" * 121 }].each do |input|
      get fields_admin_transfer_path(**input, format: :json)
      assert_response :not_found
    end
  end
end
