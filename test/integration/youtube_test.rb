require "test_helper"

class YoutubeTest < ActionDispatch::IntegrationTest
  test "video links remain inert in published markup, editor documents and previews" do
    member = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Clips")
    source = "https://www.youtube.com/watch?v=AbC_xYz-123&feature=shared"
    topic = forum.start_topic(member, "Concert", source, markup: "markdown")
    get topic_path(topic)
    assert_response :success
    assert_select "article .body a[href=?]", source, text: source
    assert_select "iframe, script[src^='https:'], img[src^='https:']", count: 0
    assert_select "script[defer][src*='youtube']"
    assert_match(/frame-src https:\/\/www\.youtube-nocookie\.com(?:;|$)/, response.headers["Content-Security-Policy"])
    sign_in(member)
    get edit_post_path(topic.posts.first)
    assert_select "template.initial-document a[href=?]", source, text: source
    assert_select "textarea[name=body]", text: source
    %w[markdown bbcode plain].each do |markup|
      post preview_path, params: { markup: markup, body: source }, as: :json
      assert_response :success
      fragment = Nokogiri::HTML5.fragment(response.parsed_body.fetch("html"))
      assert_equal source, fragment.text
      assert_empty fragment.css("iframe, img, script")
      assert_equal (markup == "plain" ? 0 : 1), fragment.css("a").size
    end
  end
end
