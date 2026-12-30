require "test_helper"

class MemberDirectoryTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Birch")
    @writer = create_member(name: "River_2")
    @numeric = create_member(name: "2River")
    @forum = Category.create!(name: "Club").forums.create!(name: "Workshop")
    @first = @forum.start_topic(@reader, "Public walk", "On the bridge")
    @second = @forum.start_topic(@writer, "Summer", "Outside")
    @first.posts.create!(member: @reader, body: "Another public post")
  end

  test "directory uses literal name matches, initials and a stable order" do
    get members_path(name: "ivER")
    assert_equal %w[2River River_2], names
    get members_path(name: "_")
    assert_equal %w[River_2], names
    get members_path(name: "%")
    assert_select ".directory p", "No members match this search."
    get members_path(initial: "r")
    assert_equal %w[River_2], names
    get members_path(initial: "0-9")
    assert_equal %w[2River], names
    get members_path(initial: "?", sort: "name DESC")
    assert_equal %w[2River Birch River_2], names
    @writer.update!(created_at: 1.day.from_now)
    get members_path(sort: "newest")
    assert_equal @writer.name, names.first
  end

  test "private activity is absent from counts, recent titles and most posts sorting" do
    private_forum = @forum.category.forums.create!(name: "Notes", access_mode: "members")
    private_topic = private_forum.start_topic(@writer, "Purple sentinel", "Hidden")
    2.times { private_topic.posts.create!(member: @writer, body: "Another") }
    get members_path(sort: "posts")
    assert_equal %w[Birch River_2 2River], names
    assert_select ".member-latest a", text: "Summer"
    assert_not_includes response.body, private_topic.title
    get member_path(@writer)
    assert_equal ["1", "1"], css_select(".profile-main dd").map(&:text).last(2)
    assert_select ".profile-actions a[href=?]", search_path(author: @writer.name)
    assert_not_includes response.body, private_topic.title
    sign_in(@reader)
    get members_path(sort: "posts")
    assert_equal %w[River_2 Birch 2River], names
    assert_select ".member-latest a", text: private_topic.title
    get member_path(@writer)
    assert_equal ["4", "2"], css_select(".profile-main dd").map(&:text).last(2)
    private_forum.update!(access_mode: "staff")
    get members_path(sort: "posts")
    assert_equal %w[Birch River_2 2River], names
    assert_not_includes response.body, private_topic.title
  end

  test "old imported posts do not displace a newer one on profile or directory" do
    topic = @forum.start_topic(@writer, "Winter", "Before summer")
    topic.posts.first.update!(created_at: 1.year.ago)
    get members_path(name: @writer.name)
    assert_select ".member-latest a", "Summer"
    get member_path(@writer)
    assert_equal %w[Summer Winter], css_select(".member-history strong a").map(&:text)
  end

  test "directory filters survive paging while unverified names stay private" do
    MemberDirectory::PER_PAGE.times { |n| create_member(name: "Rose#{n}") }
    create_member(name: "RoseHidden", verified_at: nil)
    get members_path(name: "rose", sort: "newest", initial: "R")
    assert_select ".directory .row", MemberDirectory::PER_PAGE
    assert_select ".pages", 0
    create_member(name: "RoseLast")
    get members_path(name: "rose", sort: "newest", initial: "R")
    get css_select("a[rel=next]").sole["href"]
    assert_equal %w[Rose0], names
    assert_select ".directory a[aria-current=page]", "R"
  end

  private

  def names
    css_select(".member-name strong a").map(&:text)
  end
end
