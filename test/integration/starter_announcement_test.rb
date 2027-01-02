require "test_helper"

class StarterAnnouncementTest < ActionDispatch::IntegrationTest
  test "a fresh board reserves news for owners and lets members reply" do
    Rails.application.load_seed
    assert_equal 6, Forum.count
    news = Forum.find_by!(name: "Announcements")
    assert ForumAccess.new(nil).allowed?(news, :read)
    owner = create_member(name: "Host", role: "owner")
    member = create_member
    assert ForumAccess.new(owner).allowed?(news, :create_topic)
    refute ForumAccess.new(member).allowed?(news, :create_topic)
    assert ForumAccess.new(member).allowed?(news, :reply)
    Forum.where.not(id: news.id).each { |forum| assert ForumAccess.new(member).allowed?(forum, :create_topic) }
    sign_in member
    get forum_path(news)
    assert_select "a[href=?]", new_forum_topic_path(news), count: 0
    get new_forum_topic_path(news)
    assert_response :forbidden
    assert_no_difference "Topic.count" do
      post forum_topics_path(news), params: { title: "Special edition", body: "A few words" }
      assert_response :forbidden
    end
    topic = news.start_topic(owner, "Club opening", "Welcome")
    get topic_path(topic)
    assert_select "form[action=?]", topic_posts_path(topic)
  end

  test "the installer previews three audiences and can close replies without granting powers" do
    Rails.application.load_seed
    news = Forum.find_by!(name: "Announcements")
    token = OwnerSetup.issue!
    get owner_setup_path
    assert_select ".starter-access th", count: 3
    assert_select "input[name=announcement_replies][checked]"
    post owner_setup_path, params: fields(token).merge(announcement_replies: "0", password_confirmation: "mismatch")
    assert_response :unprocessable_content
    assert Member.none?
    assert news.forum_grants.sole.can_reply?
    post owner_setup_path, params: fields(token).merge(announcement_replies: "0")
    assert_redirected_to new_session_path
    owner = Member.sole
    member = create_member
    assert ForumAccess.new(owner).allowed?(news, :create_topic)
    rights = ForumAccess.new(member)
    assert rights.allowed?(news, :read)
    refute rights.allowed?(news, :reply)
    refute rights.allowed?(news, :create_topic)
    sign_in member
    topic = news.start_topic(owner, "Club opening", "Welcome")
    post topic_posts_path(topic), params: { body: "Thanks!" }
    assert_response :forbidden
    assert_equal 1, topic.posts.count
    delete session_path
    post session_path, params: { email: owner.name, password: fields(token)[:password] }
    assert_redirected_to new_two_factor_path
    follow_redirect!
    post two_factor_path, params: { otp_code: ROTP::TOTP.new(css_select("#setup-key").first.text).now }
    RegistrationSetting.configure!("closed")
    get registration_settings_path
    assert_select "a[href=?]", admin_preview_path, text: "preview access"
    get admin_preview_path(member_name: member.name)
    assert_select "#forum_#{news.id} .acp-yes", count: 2
  end

  test "re-running seeds or posting an installer preference never changes a pre-existing forum" do
    category = Category.create!(name: "Community")
    forum = category.forums.create!(name: "Announcements")
    Rails.application.load_seed
    assert_empty ForumGrant.all
    assert_equal 1, Forum.count
    token = OwnerSetup.issue!
    get owner_setup_path
    assert_select ".starter-access", count: 0
    post owner_setup_path, params: fields(token).merge(announcement_replies: "0")
    assert_redirected_to new_session_path
    assert_empty forum.forum_grants
    assert_equal "inherit", forum.reload.access_mode
  end

  private

  def fields(token)
    { token: token, board_name: "The Aviary", owner_name: "Jay", password: "a rather long password",
      password_confirmation: "a rather long password" }
  end
end
