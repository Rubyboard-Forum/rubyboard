require "test_helper"

class RankLabelsTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Cedar")
    @reader = create_member(name: "Juniper")
    category = Category.create!(name: "Town")
    @forum = category.forums.create!(name: "Square")
    @topic = @forum.start_topic(@author, "Public walk", "On the bridge")
    @private = category.forums.create!(name: "Members", access_mode: "members")
    @private.start_topic(@author, "Members walk", "Past the fountain")
    @regular = Rank.create!(name: "Regular", minimum_posts: 2)
    @visitor = Rank.create!(name: "New arrival", minimum_posts: 1)
  end

  test "automatic titles use the current reader's visible count on all three surfaces" do
    pages.each do |path|
      get path
      assert_response :success
      assert_select ".rank-label", text: @visitor.name
      assert_select ".rank-label", text: @regular.name, count: 0
    end
    sign_in(@reader)
    pages.each do |path|
      get path
      assert_response :success
      assert_select ".rank-label", text: @regular.name
    end
    @private.update!(access_mode: "staff")
    get member_path(@author)
    assert_select ".rank-label", text: @visitor.name
    assert_select ".rank-label", text: @regular.name, count: 0
  end

  test "a manual title has display precedence without granting staff or group access" do
    special = Rank.create!(name: "Archivist")
    @author.update!(rank: special)
    @private.update!(access_mode: "staff")
    sign_in(@author)
    pages.each do |path|
      get path
      assert_select ".rank-label", text: special.name
      assert_select ".rank-label", text: @visitor.name, count: 0
    end
    get forum_path(@private)
    assert_response :not_found
    get administration_path
    assert_response :forbidden
    patch profile_path, params: { member: { signature: "Hello", rank_id: "" } }
    assert_equal special, @author.reload.rank
  end

  test "profile counts all visible posts beyond the recent activity page" do
    20.times { |i| @topic.posts.create!(member: @author, body: "Walk #{i}") }
    Rank.create!(name: "Explorer", minimum_posts: 21)
    get member_path(@author)
    assert_select ".rank-label", text: "Explorer"
    assert_select ".row", count: 20
  end

  private

  def pages
    [members_path, member_path(@author), topic_path(@topic)]
  end
end
