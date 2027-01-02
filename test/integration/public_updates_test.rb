require "test_helper"

class PublicUpdatesTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member
    @room = Category.create!(name: "Board").forums.create!(name: "Public")
    @topic = @room.start_topic(@author, "Cats & <Dogs>", "Intro")
    @first = @topic.posts.first
  end

  test "RSS always has guest permissions and includes no body or hidden titles" do
    private_room = @room.category.forums.create!(name: "Hide", access_mode: "members")
    private_room.start_topic(@author, "Secret", "Members only")
    hidden = @room.start_topic(@author, "Deleted", "Removed")
    hidden.posts.first.update_columns(removed_at: Time.current)
    sign_in(@author)
    get public_feed_path
    assert_response :success
    assert_equal "application/rss+xml", response.media_type
    xml = Nokogiri::XML(response.body) { |c| c.strict }
    assert_equal [@topic.title], xml.xpath("//item/title").map(&:text)
    assert_equal post_url(@first), xml.at_xpath("//item/link").text
    assert_not_includes response.body, "Intro"
    assert_includes response.headers["Cache-Control"], "no-store"
    @room.update!(access_mode: "members")
    get public_feed_path
    assert_empty Nokogiri::XML(response.body).xpath("//item")
  end

  test "polling follows the first new visible post, leaves read marks alone and rechecks access" do
    sign_in(@author)
    get topic_path(@topic)
    path = activity_topic_path(@topic, after: @first.id)
    assert_select "[data-activity=?]", path
    finish_reading(@topic, @first)
    get path
    assert_nil response.parsed_body.fetch("path")
    @topic.posts.create!(member: @author, body: "Hidden").update_columns(removed_at: Time.current)
    reply = @topic.posts.create!(member: @author, body: "Second")
    @topic.posts.create!(member: @author, body: "Third")
    get path
    assert_equal post_path(reply), response.parsed_body.fetch("path")
    assert_equal @first.id, @author.read_marks.first.post_id
    @room.update!(access_mode: "staff")
    get path
    assert_response :not_found
    assert_empty response.body
  end
end
