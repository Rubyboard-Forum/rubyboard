require "test_helper"

class MemberMenuTest < ActionDispatch::IntegrationTest
  test "a member has personal shortcuts, readable labels and a real sign-out form" do
    member = create_member(name: "Willow")
    sign_in(member)
    get root_path
    assert_select "details.account:not([open]) summary[aria-describedby=member-status]"
    assert_select "#member-status", /Willow/
    assert_select ".member-panel" do
      assert_select "a.member-identity[href=?]", member_path(member), text: /My profile/
      [edit_profile_path, conversations_path, alerts_path, new_posts_path, bookmarks_path,
       subscriptions_path, drafts_path, reports_path, sessions_path].each do |path|
        assert_select "a[href=?] .menu-icon[aria-hidden=true]", path, count: 1
      end
      assert_select "form[action=?] button", session_path, text: "Sign out"
      assert_select ".member-section, .menu-count", count: 0
    end
    get alerts_path
    assert_select ".member-panel a[aria-current=page][href=?]", alerts_path
  end

  test "forum moderation appears only for assigned staff and does not include administration" do
    member = create_member(name: "Pine")
    team = Group.create!(name: "Guides", color: "#254886")
    team.memberships.create!(member: member)
    forum = Category.create!(name: "Trees").forums.create!(name: "Trails", access_mode: "public")
    grant = forum.forum_grants.create!(group: team, audience: "group", can_view: true, can_read: true, can_moderate: true)
    sign_in(member)
    get root_path
    assert_select ".member-section", text: "Moderation"
    [moderation_center_path, moderation_reports_path, post_reviews_path, moderation_log_path, forum_bans_path].each do |path|
      assert_select ".member-panel a[href=?]", path
    end
    assert_select ".member-panel a[href=?]", administration_path, count: 0
    grant.destroy!
    get root_path
    assert_select ".member-section", count: 0
    assert_select ".member-panel a[href=?]", forum_bans_path, count: 0
  end

  test "owners get administration and registration links with conditional invitations" do
    owner = create_member(name: "Host", role: "owner")
    sign_in(owner)
    RegistrationSetting.configure!("invite")
    get root_path
    [administration_path, registration_settings_path, invitations_path].each do |path|
      assert_select ".member-panel a[href=?]", path, count: 1
    end
    RegistrationSetting.configure!("approval")
    get root_path
    assert_select ".member-panel a[href=?]", invitations_path, count: 0
    assert_select ".member-panel a[href=?]", registration_settings_path, count: 1
  end
end
