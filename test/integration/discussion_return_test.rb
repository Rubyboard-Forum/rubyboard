require "test_helper"

class DiscussionReturnTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member
    @forum = Category.create!(name: "Club").forums.create!(name: "Writing")
    @topic = @forum.start_topic(@reader, "Pens", "Parker")
    10.times { @topic.posts.create!(member: @reader, body: "Refill") }
    @post = @topic.posts.last
    @target = { back_topic: @topic.id, back_post: @post.id }
    @login = { email: @reader.name, password: "correct horse battery staple" }
  end

  test "a failed login preserves the discussion and a successful login returns to the exact reply" do
    get new_session_path(@target)
    assert_select "input[name=back_topic][value=?]", @topic.id.to_s
    post session_path, params: @login.merge(@target).merge(password: "typo")
    assert_response :unprocessable_content
    assert_select "input[name=back_post][value=?]", @post.id.to_s
    post session_path, params: @login.merge(@target)
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{@post.id}")
  end

  test "the discussion destination survives an authenticator challenge" do
    @reader.update!(role: "owner", otp_secret: ROTP::Base32.random)
    post session_path, params: @login.merge(@target)
    assert_redirected_to new_two_factor_path
    post two_factor_path, params: { otp_code: ROTP::TOTP.new(@reader.otp_secret).now, back_topic: "111" }
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{@post.id}")
  end

  test "hidden and malformed destinations fall back safely" do
    @forum.update!(access_mode: "staff")
    post session_path, params: @login.merge(@target)
    assert_redirected_to root_path
    other = open_session
    other.post session_path, params: @login.merge(back_topic: "//example.org", return_to: "https://example.org")
    other.assert_redirected_to root_path
  end

  test "sign in to reply opens the composer for the actual post, even when the page moved" do
    post session_path, params: @login.merge(@target).merge(back_reply: 1, back_page: 1)
    assert_redirected_to topic_path(@topic, page: 2, reply_to_id: @post.id, anchor: "reply")
    follow_redirect!
    assert_select "#composer input[name=reply_to_id][checked][value=?]", @post.id.to_s
  end

  test "a lock during sign in is explained without losing the reader's place" do
    @topic.update!(locked: true)
    post session_path, params: @login.merge(@target).merge(back_reply: 1)
    assert_redirected_to topic_path(@topic, page: 2, anchor: "post-#{@post.id}")
    follow_redirect!
    assert_select ".notice", /This topic is locked/
    assert_select "#composer", count: 0
  end
end
