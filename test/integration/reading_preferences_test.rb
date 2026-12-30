require "test_helper"

class ReadingPreferencesTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Silver")
    @observer = create_member(name: "Bronze")
  end

  test "classic and hidden presence by default, locale follows the member across browsers" do
    forum = Category.create!(name: "Club").forums.create!(name: "Talk")
    topic = forum.start_topic(@reader, "Board games", "Who is playing?")
    topic.posts.first.update!(created_at: Time.utc(2026, 12, 18, 19, 30))
    sign_in(@reader)
    get edit_profile_path
    assert_select "html[lang=en][data-theme=classic]"
    assert_select "select#member_theme option[selected][value=classic]"
    assert_select "#member_show_online[checked]", 0
    assert_select "label[for=member_show_online]"
    assert_select "#member_show_online[aria-describedby=presence-help]"
    patch profile_path, params: { member: { theme: "midnight", locale: "en-GB", time_zone: "Madrid" } }
    assert_redirected_to member_path(@reader)
    another = open_session
    another.sign_in(@reader)
    another.get topic_path(topic)
    another.assert_select "html[lang=en-GB][data-theme=midnight]"
    another.assert_select ".posthead time", text: "18 Dec 2026 at 20:30"
    another.assert_select ".translation_missing", 0
    guest = open_session
    guest.get topic_path(topic)
    guest.assert_select "html[lang=en][data-theme=classic]"
    guest.assert_select ".posthead time", text: "Dec 18, 2026 at 7:30 pm"
  end

  test "unsupported preferences roll back as a unit and a forged id cannot update a peer" do
    sign_in(@reader)
    patch profile_path, params: { member: { theme: "midnight", locale: "xyz", show_online: "1" } }
    assert_response :unprocessable_content
    assert_select "p[role=alert]"
    assert_equal "classic", @reader.reload.theme
    refute @reader.show_online?
    patch profile_path, params: { member: { theme: "../test" } }
    assert_response :unprocessable_content
    patch profile_path, params: { id: @observer.id, member: { id: @observer.id, show_online: "1" } }
    assert @reader.reload.show_online?
    refute @observer.reload.show_online?
  end

  test "online status is opt-in and never visible to guests or blocked peers" do
    sign_in(@reader)
    viewer = open_session
    viewer.sign_in(@observer)
    check_presence(viewer, false)
    patch profile_path, params: { member: { show_online: "1" } }
    check_presence(viewer, true)
    check_presence(open_session, false)
    [@reader, @observer].permutation.each do |member, blocked|
      block = MessageBlock.create!(member: member, blocked: blocked)
      check_presence(viewer, false)
      block.destroy!
    end
    patch profile_path, params: { member: { show_online: "0" } }
    check_presence(viewer, false)
  end

  test "presence expires even with background requests and clearing the last login hides it" do
    @reader.update!(show_online: true)
    sign_in(@reader)
    viewer = open_session
    viewer.sign_in(@observer)
    check_presence(viewer, true)
    travel 11.minutes do
      get root_path, headers: { "Sec-Fetch-Dest" => "empty" }
      get root_path, xhr: true
      check_presence(viewer, false)
      get members_path, headers: { "Sec-Fetch-Dest" => "document" }
      check_presence(viewer, true)
      delete session_path
      check_presence(viewer, false)
    end
  end

  test "multiple devices show once and expired or suspended logins do not count" do
    @reader.update!(show_online: true)
    sign_in(@reader)
    open_session.sign_in(@reader)
    assert_equal [@reader.id], Member.online_for(@observer).ids
    @reader.sessions.update_all(created_at: 31.days.ago)
    assert_empty Member.online_for(@observer)
    sign_in(@reader)
    @reader.update_column(:suspended_at, Time.current)
    assert_empty Member.online_for(@observer)
  end

  private

  def check_presence(viewer, visible)
    viewer.get root_path
    viewer.assert_select ".presence .online a", text: @reader.name, count: visible ? 1 : 0
    viewer.assert_select ".presence time", 0
    [members_path, member_path(@reader)].each do |url|
      viewer.get url
      viewer.assert_select ".online", count: visible ? 1 : 0
      viewer.assert_select ".online time", 0
    end
  end
end
