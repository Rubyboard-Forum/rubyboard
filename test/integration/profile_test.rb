require "test_helper"

class ProfileTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member(name: "Sol", email: "sol@example.org")
  end

  test "guests must sign in to edit or save a profile" do
    get edit_profile_path
    assert_redirected_to new_session_path
    patch profile_path, params: { id: @member.id, member: { name: "Pretender" } }
    assert_redirected_to new_session_path
    assert_equal "Sol", @member.reload.name
  end

  test "profile editor updates public fields and time zone without publishing email" do
    sign_in(@member)
    get edit_profile_path
    assert_response :success
    assert_select "input[type=radio]", Member::AVATARS.size
    assert_select "select[name='member[time_zone]']"
    assert_select "textarea[maxlength='160']"
    assert_select ".account a[href=?]", sessions_path, text: "Devices"
    assert_select ".account a[href=?]", invitations_path, count: 0
    patch profile_path, params: { member: {
      name: "Solstice", time_zone: "Madrid", avatar: "green", signature: "<b>Small hours</b>"
    } }
    assert_redirected_to member_path(@member)
    follow_redirect!
    assert_select "h1", "Solstice"
    assert_select ".subject .pixel.green"
    assert_includes response.body, "&lt;b&gt;Small hours&lt;/b&gt;"
    assert_not_includes response.body, @member.email
    assert_equal "Madrid", @member.reload.time_zone
  end

  test "a forged profile update cannot change another member, credentials or permissions" do
    sign_in(@member)
    other = create_member(name: "Luna", email: "luna@example.org")
    original_digest = @member.password_digest
    patch profile_path, params: {
      id: other.id, member_id: other.id,
      member: { id: other.id, signature: "Public", role: "owner", email: "other@example.org",
        password: "my new secret phrase", verified_at: nil, suspended_at: Time.current }
    }
    assert_redirected_to member_path(@member)
    assert_equal "Public", @member.reload.signature
    assert_not_equal "Public", other.reload.signature
    assert_equal "sol@example.org", @member.email
    assert_equal original_digest, @member.password_digest
    assert_not @member.staff?
    assert @member.verified?
    assert_not @member.suspended?
  end

  test "avatar, time zone and signature limits are enforced on the server" do
    sign_in(@member)
    original = @member.attributes
    [{ avatar: "bogus" }, { time_zone: "Atlantis" }, { signature: "x" * 161 }].each do |attrs|
      patch profile_path, params: { member: attrs }
      assert_response 422
      assert_select ".editor .alert"
    end
    assert_equal original.slice("avatar", "time_zone", "signature"), @member.reload.attributes.slice("avatar", "time_zone", "signature")
  end

  test "display names cannot collide ignoring case" do
    create_member(name: "Luna", email: "luna@example.org")
    sign_in(@member)
    patch profile_path, params: { member: { name: "lUNa" } }
    assert_response 422
    assert_equal "Sol", @member.reload.name
  end

  test "a member's preferred time zone is used for dated posts" do
    @member.update!(time_zone: "Tokyo")
    board = Category.create!(name: "Club").forums.create!(name: "Talk", description: "Anything")
    topic = board.start_topic(@member, "Japan", "Hello")
    topic.posts.first.update!(created_at: Time.utc(2026, 1, 1, 20, 15))
    sign_in(@member)
    get topic_path(topic)
    assert_select 'time[title="Tokyo"]', text: "Jan 2, 2026 at 5:15 am"
  end
end
