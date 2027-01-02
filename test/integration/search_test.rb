require "test_helper"

class SearchTest < ActionDispatch::IntegrationTest
  setup do
    category = Category.create!(name: "Club")
    @forest = category.forums.create!(name: "Forest")
    @coast = category.forums.create!(name: "Coast")
    @sam = create_member(name: "Sam")
    @ivy = create_member(name: "Ivy")
    @topic = @forest.start_topic(@sam, "A walk among the pines", "Look for mushrooms.")
    @reply = @topic.posts.create!(member: @ivy, body: "A mushroom field guide")
    @beach = @coast.start_topic(@ivy, "Seaweed", "A guide to brown algae.")
  end

  test "matches word prefixes in title and body without evaluating FTS operators" do
    get search_path(q: "PIN mush")
    assert_response :success
    assert_select ".row", 2
    assert_select ".row a[href=?]", post_path(@reply)
    get search_path(q: 'mush OR algae* "')
    assert_select "p", text: "No posts found."
    get search_path(q: "%")
    assert_select "p", text: "No posts found."
    get search_path(q: "🍄")
    assert_select "p", text: "No posts found."
  end

  test "search keeps non-ASCII letters in titles, subjects and replies" do
    @topic.update!(title: "東京 by night")
    @reply.update!(subject: "<edition>", body: "A café by the station—midnight.")

    assert_equal [@topic.posts.first.id], PostSearch.new(nil, q: "東京").posts.ids
    assert_equal [@reply.id], PostSearch.new(nil, q: "東京 café").posts.ids
    assert_equal [@reply.id], PostSearch.new(nil, q: "edition café midnight", topic_id: @topic.id).posts.ids
  end

  test "the filter form works without keywords and keeps the selected forum" do
    get search_path
    assert_select "form.find-posts select option", Forum.visible_to(nil).count + 1
    assert_select ".row", 0
    get search_path(forum_id: @forest.id, author: " iVy ")
    assert_select "option[value=?][selected]", @forest.id.to_s
    assert_select ".row", 1
    assert_select ".row a[href=?]", post_path(@reply)
    get search_path(forum_id: "1abc", q: "mushroom")
    assert_select ".row", 0
  end

  test "title edits, body edits, moves and deletes update the index without indexing revisions" do
    get search_path(q: "mushrooms")
    assert_select ".row", 1
    @topic.update!(title: "Spring outing")
    @reply.update!(body: "Crocuses")
    get search_path(q: "pines")
    assert_select ".row", 0
    get search_path(q: "spring crocus")
    assert_select ".row", 1
    @reply.update!(topic: @beach)
    get search_path(q: "seaweed crocus", forum_id: @coast.id)
    assert_select ".row a[href=?]", post_path(@reply)
    @reply.destroy!
    get search_path(q: "crocus")
    assert_select ".row", 0
    @beach.posts.create!(member: @sam, body: "A crocus grows here too")
    get search_path(q: "crocus")
    assert_select ".row", 1
  end

  test "forum visibility limits result counts, filter choices and direct queries" do
    get search_path(q: "guide")
    assert_select ".row", 2
    Forum.where(id: @forest.id).scoping do
      get search_path(q: "guide")
      assert_select ".row", 1
      assert_select "option[value=?]", @coast.id.to_s, count: 0
      assert_not_includes response.body, "Seaweed"
      get search_path(forum_id: @coast.id)
      assert_select ".row", 0
    end
  end

  test "dates include the last day in the reader's time zone" do
    @sam.update!(time_zone: "Pacific Time (US & Canada)")
    sign_in(@sam)
    @topic.posts.first.update!(created_at: Time.utc(2026, 6, 12, 6, 59, 59))
    @reply.update!(created_at: Time.utc(2026, 6, 12, 7))
    get search_path(q: "mush", from: "2026-06-11", to: "2026-06-11")
    assert_select ".row", 1
    assert_select ".row a[href=?]", post_path(@topic.posts.first)
    get search_path(q: "mush", from: "2026-06-12", to: "2026-06-11")
    assert_select "[role=alert]", /start date/
    assert_select ".row", 0
    get search_path(q: "mush", to: "2026-02-31")
    assert_select "[role=alert]", /YYYY-MM-DD/
  end

  test "newest results come first and page links keep all filters" do
    PostSearch::PER_PAGE.times { @topic.posts.create!(member: @ivy, body: "Mushroom logbook") }
    filters = { q: "mush", author: "Ivy", forum_id: @forest.id, from: Date.yesterday.iso8601, to: Date.tomorrow.iso8601 }
    get search_path(filters)
    assert_select ".row", PostSearch::PER_PAGE
    assert_select ".row a[href=?]", post_path(@reply), count: 0
    get css_select("a[rel=next]").first["href"]
    assert_select ".row", 1
    assert_select ".row a[href=?]", post_path(@reply)
    assert_select "a[rel=prev][href=?]", search_path(filters.merge(page: 1))
  end

  test "a schema load without triggers self-repairs on first search" do
    get search_path(q: "mush")
    Post.with_connection do |db|
      postgresql = db.adapter_name == "PostgreSQL"
      db.execute(postgresql ? "DROP TRIGGER index_changed_post ON posts" : "DROP TRIGGER index_changed_post")
      @reply.update!(body: "Sunrise")
      get search_path(q: "sunrise")
      assert_select ".row a[href=?]", post_path(@reply)
      get search_path(q: "sunrise")
      assert_select ".row", 1
      @reply.update!(body: "Daybreak")
      get search_path(q: "sunrise")
      assert_select ".row", 0
      get search_path(q: "daybreak")
      assert_select ".row a[href=?]", post_path(@reply)
    end
  end
end
