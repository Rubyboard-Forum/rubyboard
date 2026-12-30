require "test_helper"

class PublicIndexTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @member = create_member
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Public")
    @staff = category.forums.create!(name: "Members", access_mode: "members")
    @private = category.forums.create!(name: "Nested", parent: @staff)
    @topic = @forum.start_topic(@member, "Album", "My first post")
    @hidden = @private.start_topic(@owner, "Restricted", "Secret notes")
  end

  test "the default and a withdrawal do not advertise pages" do
    2.times do |pass|
      get root_path
      assert_private
      get robots_path
      assert_response :success
      assert_equal "text/plain", response.media_type
      assert_no_match(/Sitemap:/, response.body)
      get sitemap_path
      assert_response :not_found
      get sitemap_part_path("forums", 1)
      assert_response :not_found
      if pass.zero?
        set_public(true)
        set_public(false)
      end
    end
  end

  test "owners can turn on discovery while guests and members cannot" do
    patch admin_board_settings_path, params: { revision: "new", board_setting: { public_indexing: 1 } }
    assert_redirected_to new_session_path
    sign_in(@member)
    patch admin_board_settings_path, params: { revision: "new", board_setting: { public_indexing: 1 } }
    assert_response :forbidden
    assert_not BoardSetting.current.allow_public_index?
    delete session_path
    sign_in(@owner)
    get admin_board_settings_path
    assert_select "#board_setting_public_indexing:not([checked])"
    patch admin_board_settings_path, params: { revision: "new", board_setting: { public_indexing: "unexpected" } }
    assert_response :bad_request
    assert_not BoardSetting.current.allow_public_index?
    patch admin_board_settings_path, params: { revision: "new", board_setting: { public_indexing: 1 } }
    assert_redirected_to admin_board_settings_path
    follow_redirect!
    assert_select "#board_setting_public_indexing[checked]"
    assert_select "a[href=?]", sitemap_path
    assert_private
  end

  test "a guest can index only canonical successful public reading pages" do
    set_public(true)
    @topic.posts.create!(member: @owner, body: "Second page")
    [root_path, faq_path, forum_path(@forum), topic_path(@topic), topic_path(@topic, page: 2)].each do |path|
      get path
      assert_canonical path
    end
    get topic_path(@topic), headers: { "Accept" => "*/*" }
    assert_canonical topic_path(@topic)
    get topic_path(@topic, page: 1)
    assert_canonical topic_path(@topic)
    [members_path, search_path(q: "Album"), new_session_path, topic_path(@topic, page: 99),
      topic_path(@topic, quote: @topic.posts.first.id), root_path(extra: 1)].each do |path|
      get path
      assert_private
    end
    get topic_path(@hidden)
    assert_response :not_found
    assert_equal "noindex", response.headers["X-Robots-Tag"]
    assert_no_match(/Secret notes/, response.body)
    sign_in(@owner)
    [root_path, topic_path(@topic), topic_path(@hidden), forum_path(@private)].each do |path|
      get path
      assert_private
    end
  end

  test "sitemaps reflect guest access even for owners and drop removed or restricted topics" do
    set_public(true)
    sign_in(@owner)
    get robots_path
    assert_equal "User-agent: *\nDisallow:\nSitemap: #{sitemap_url}\n", response.body
    assert_equal [sitemap_part_url("forums", 1), sitemap_part_url("topics", 1)], locations(sitemap_path)
    assert_equal [root_url, faq_url, forum_url(@forum)], locations(sitemap_part_path("forums", 1))
    parts = sitemap_part_path("topics", 1)
    assert_equal [topic_url(@topic)], locations(parts)
    get sitemap_part_path("topics", 2)
    assert_response :not_found
    @topic.posts.first.update_column(:removed_at, Time.current)
    assert_equal [sitemap_part_url("forums", 1)], locations(sitemap_path)
    get parts
    assert_response :not_found
    @forum.update!(access_mode: "staff")
    assert_equal [root_url, faq_url], locations(sitemap_part_path("forums", 1))
    assert_not_includes response.body, @hidden.title
  end

  test "empty boards still have one discoverable landing page list" do
    set_public(true)
    @forum.update!(access_mode: "members")
    assert_equal [sitemap_part_url("forums", 1)], locations(sitemap_path)
    assert_equal [root_url, faq_url], locations(sitemap_part_path("forums", 1))
    get sitemap_part_path("forums", 2)
    assert_response :not_found
  end

  private

  def set_public(value)
    BoardSetting.current.update!(public_indexing: value, posts_per_page: 1)
  end

  def locations(path)
    get path
    assert_response :success
    assert_equal "application/xml", response.media_type
    xml = Nokogiri::XML(response.body) { |config| config.strict.nonet }
    xml.xpath("//s:loc", "s" => "http://www.sitemaps.org/schemas/sitemap/0.9").map(&:text)
  end

  def assert_private
    assert_response :success
    assert_equal "noindex", response.headers["X-Robots-Tag"]
    assert_select "meta[name=robots][content=noindex]"
    assert_select "link[rel=canonical]", count: 0
  end

  def assert_canonical(path)
    assert_response :success
    assert_nil response.headers["X-Robots-Tag"]
    assert_select "meta[name=robots]", count: 0
    assert_select "link[rel=canonical][href=?]", request.base_url + path
  end
end
