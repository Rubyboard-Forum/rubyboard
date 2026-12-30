require "test_helper"

class BoardHelpTest < ActionDispatch::IntegrationTest
  test "FAQ explains the current signup mode without advertising unavailable actions" do
    { "automatic" => "straight away", "approval" => "must approve", "closed" => "Registration is closed",
      "invite" => "by invitation", "open" => "follow the link" }.each do |mode, phrase|
      RegistrationSetting.configure!(mode)
      get faq_path
      assert_response :success
      assert_includes response.body, phrase
      assert_select ".board-faq a[href=?]", new_registration_path, count: (%w[automatic approval open].include?(mode) ? 1 : 0)
      assert_select ".board-faq a[href=?]", conversations_path, count: 0
    end
    RegistrationSetting.configure!("approval", daily_limit: 1)
    RegistrationCount.create!(day: Time.now.utc.to_date, registrations: 1)
    get faq_path
    assert_includes response.body, "midnight UTC"
    assert_select ".board-faq a[href=?]", new_registration_path, count: 0
    BoardSetting.current.update!(read_only: true)
    get faq_path
    assert_includes response.body, "Registration is paused"
    assert_select ".board-faq a[href=?]", new_registration_path, count: 0
  end

  test "help and muted forums show only links the viewer can follow" do
    member = create_member
    category = Category.create!(name: "Club")
    public_forum = category.forums.create!(name: "Outings")
    hidden = category.forums.create!(name: "Private guides", access_mode: "staff")
    [public_forum, hidden].each { |forum| ForumMute.create!(member: member, forum: forum) }
    sign_in member
    get root_path
    assert_select "footer a[href=?]", faq_path
    get faq_path
    assert_select ".board-faq a[href=?]", saved_searches_path
    get subscriptions_path
    assert_select ".muted-forums a[href=?]", forum_path(public_forum)
    assert_select ".muted-forums form[action=?]", forum_mute_path(public_forum)
    assert_not_includes response.body, hidden.name
    get bookmarks_path
    assert_select ".muted-forums", count: 0
  end
end
