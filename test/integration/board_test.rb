require "test_helper"

class EmptyBoardTest < ActionDispatch::IntegrationTest
  test "board totals agree with each count" do
    get root_path
    assert_select ".stats span", text: "0 members"
    author = create_member
    forum = Category.create!(name: "Community").forums.create!(name: "News")
    forum.start_topic(author, "Welcome", "Hello everyone")
    get root_path
    %w[member topic post].each { |noun| assert_select ".stats span", text: "1 #{noun}" }

    get root_path, params: { language: "es-ES" }
    %w[miembro tema mensaje].each { |noun| assert_select ".stats span", text: "1 #{noun}" }
  end

  test "an empty board can be read before the first registration" do
    get root_path
    assert_response :success
    assert_select ".panel p", text: "No forums have been added yet."
    assert_select ".stats a", 0
    get members_path
    assert_select ".panel p", text: "No members yet."
    get new_posts_path
    assert_select ".panel p", text: "No topics yet."
  end
end

class BoardTest < ActionDispatch::IntegrationTest
  setup do
    load Rails.root.join("db/demo.rb")
    @member = create_member(name: "Moss", email: "moss@example.org")
    @topic = Topic.find_by!(title: "What are you working on?")
    @forum = @topic.forum
  end

  test "the preview is local only" do
    get root_path, env: { "REMOTE_ADDR" => "203.0.113.15" }
    assert_response :forbidden
  end

  test "guests can browse the board, directory and public profiles without seeing email addresses" do
    get root_path
    assert_response :success
    assert_select "details.panel", 2
    assert_select ".row.grid", 6
    assert_select "a[href=?]", new_session_path, text: "Sign in"
    assert_select "button", text: "Mark forums read", count: 0
    assert_select ".account", 0
    assert_not_includes response.body, @member.email
    get forum_path(@forum)
    assert_select ".subject strong a", text: @topic.title
    assert_select "a[href=?]", new_forum_topic_path(@forum), count: 0
    get members_path
    assert_select ".row", Member.directory.count
    assert_not_includes response.body, @member.email
    get member_path(@member)
    assert_select "h1", "Moss"
    assert_not_includes response.body, @member.email
    assert_select "a[href=?]", edit_profile_path, count: 0
  end

  test "unverified signups stay out of public member pages and board statistics" do
    @member.update_column(:verified_at, nil)
    get root_path
    assert_select "a[href=?]", member_path(@member), count: 0
    get members_path
    assert_select "a[href=?]", member_path(@member), count: 0
    get member_path(@member)
    assert_response :not_found
  end

  test "guest search, last-post links and new posts never create read marks" do
    assert_no_difference "ReadMark.count" do
      get search_path(q: "hallway")
      assert_select ".row a", text: @topic.title
      get new_posts_path
      assert_select ".row a", text: @topic.title
      get root_path
      link = css_select(".last a").find { |a| a.text == @topic.title }
      assert_equal post_path(@topic.posts.last), link["href"]
      get link["href"]
      assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{@topic.posts.last.id}")
      follow_redirect!
      assert_select "article#post-#{@topic.posts.last.id}"
      assert_select "#reply", 0
      get topic_path(@topic, quote: @topic.posts.first.id)
      assert_select "#reply", 0
      assert_select "a", text: "Sign in to reply"
    end
  end

  test "guests cannot write even by supplying a valid member ID" do
    assert_no_difference ["Post.count", "Topic.count", "ReadMark.count"] do
      get new_forum_topic_path(@forum)
      assert_redirected_to new_session_path
      post forum_topics_path(@forum), params: { submission_key: SecureRandom.uuid, title: "Test", body: "Hello", member_id: @member.id }
      assert_redirected_to new_session_path
      post topic_posts_path(@topic), params: { submission_key: SecureRandom.uuid, body: "Hello", member_id: @member.id }
      assert_redirected_to new_session_path
      post mark_read_path
      assert_redirected_to new_session_path
    end
  end

  test "a reply is attributed to the signed-in member and markup stays escaped" do
    sign_in(@member)
    assert_difference "Post.count" do
      post topic_posts_path(@topic), params: { submission_key: SecureRandom.uuid, body: "<b>hello</b>", member_id: @topic.posts.first.member_id }
    end
    assert_equal @member, Post.last.member
    assert_response :see_other
    follow_redirect!
    assert_select ".body b", 0
    assert_includes response.body, "&lt;b&gt;hello&lt;/b&gt;"
    get search_path(q: "hello")
    assert_select "a", text: @topic.title
    get search_path(q: "%")
    assert_select "p", text: "No posts found."
  end

  test "a failed first post rolls back the topic and keeps the subject" do
    sign_in(@member)
    assert_no_difference ["Post.count", "Topic.count"] do
      post forum_topics_path(@forum), params: { submission_key: SecureRandom.uuid, title: "Test", body: " " }
    end
    assert_response 422
    assert_select "input[value='Test']"
  end

  test "new topic and first message commit together" do
    sign_in(@member)
    get new_forum_topic_path(@forum)
    assert_response :success
    assert_difference ["Topic.count", "Post.count"] do
      post forum_topics_path(@forum), params: { submission_key: SecureRandom.uuid, title: "New subject", body: "Hello", member_id: @topic.posts.first.member_id }
    end
    assert_equal @member, Post.last.member
    follow_redirect!
    assert_select "h1", "New subject"
    assert_select "article", 1
  end

  test "locked topics reject direct replies" do
    sign_in(@member)
    locked = Topic.find_by!(locked: true)
    assert_no_difference "Post.count" do
      post topic_posts_path(locked), params: { submission_key: SecureRandom.uuid, body: "No thanks" }
    end
    follow_redirect!
    assert_select ".alert", "This topic is locked."
    assert_select "#reply", 0
  end

  test "quote comes from the same thread" do
    sign_in(@member)
    get topic_path(@topic, quote: @topic.posts.first.id)
    assert_select "textarea", /takahiro wrote/
    get topic_path(@topic, quote: Post.where.not(topic_id: @topic.id).first.id)
    assert_response :not_found
  end

  test "marking all read is personal and a new reply is unread" do
    sign_in(@member)
    other = create_member(name: "Fern", email: "fern@example.org")
    post mark_read_path
    assert_equal 0, other.read_marks.count
    assert_includes Topic.unread_by(other), @topic
    get new_posts_path
    assert_select ".row", 0
    @topic.posts.create!(member: other, body: "An update")
    get new_posts_path
    assert_select ".row", 1
    get topic_path(@topic)
    finish_reading(@topic, @topic.posts)
    get new_posts_path
    assert_select ".row", 0
  end

  test "a new reply lands on its page and older pages do not reset progress" do
    sign_in(@member)
    5.times { @topic.posts.create!(member: @member, body: "next") }
    finish_reading(@topic, @topic.posts)
    post topic_posts_path(@topic), params: { submission_key: SecureRandom.uuid, body: "eleven" }
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{Post.last.id}")
    follow_redirect!
    assert_select "article", 1
    finish_reading(@topic, Post.last)
    get topic_path(@topic)
    finish_reading(@topic, @topic.posts.limit(10))
    assert_equal Post.last.id, @member.read_marks.find_by(topic: @topic).post_id
  end
end
