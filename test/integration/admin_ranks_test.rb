require "test_helper"

class AdminRanksTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member(name: "Willow")
    @owner = create_member(name: "Robin", role: "owner")
    @starter = Rank.create!(name: "New arrival", minimum_posts: 0)
    @special = Rank.create!(name: "Founding member")
  end

  test "rank settings and assignments require an owner" do
    get admin_ranks_path
    assert_redirected_to new_session_path
    sign_in(@member)
    get admin_ranks_path
    assert_response :forbidden
    get edit_admin_rank_path(@special)
    assert_response :forbidden
    assert_no_difference "Rank.count" do
      post admin_ranks_path, params: { rank: { name: "No" } }
      assert_response :forbidden
      patch admin_rank_path(@special), params: { rank: { name: "Renamed" } }
      assert_response :forbidden
      post assign_admin_rank_path(@special), params: { member_name: @member.name }
      assert_response :forbidden
      delete remove_admin_rank_path(@special, @owner)
      assert_response :forbidden
      delete admin_rank_path(@special), params: { confirm_name: @special.name }
      assert_response :forbidden
    end
    assert_equal "Founding member", @special.reload.name
    assert_nil @member.reload.rank_id
  end

  test "an owner creates and edits both kinds of rank" do
    sign_in(@owner)
    get admin_ranks_path
    assert_response :success
    assert_select "input[name='rank[minimum_posts]'][type=number][min='0']"
    post admin_ranks_path, params: { rank: { name: "Regular", minimum_posts: "10", member_ids: [@member.id] } }
    automatic = Rank.find_by!(name: "Regular")
    assert_equal 10, automatic.minimum_posts
    assert_redirected_to edit_admin_rank_path(automatic)
    follow_redirect!
    assert_select "input[name=member_name]", count: 0
    patch admin_rank_path(automatic), params: { rank: { name: "Contributor", minimum_posts: "25" } }
    assert_response :see_other
    assert_equal 25, automatic.reload.minimum_posts
    post admin_ranks_path, params: { rank: { name: "Guide", minimum_posts: "", member_ids: [@member.id] } }
    special = Rank.find_by!(name: "Guide")
    assert special.special?
    assert_redirected_to edit_admin_rank_path(special)
    follow_redirect!
    assert_select "input[name=member_name]"
    assert_nil @member.reload.rank_id
  end

  test "invalid thresholds cannot silently create or convert a rank" do
    sign_in(@owner)
    assert_no_difference "Rank.count" do
      ["0", "-1", "3.5", "junk", "1000001", ["3"]].each do |bad|
        post admin_ranks_path, params: { rank: { name: "Unusable", minimum_posts: bad } }
        assert_response :unprocessable_content
        assert_select "[role=alert]"
      end
    end
    patch admin_rank_path(@starter), params: { rank: { name: "Accident", minimum_posts: "x" } }
    assert_response :unprocessable_content
    assert_equal 0, @starter.reload.minimum_posts
    assert_equal "New arrival", @starter.name
    post admin_ranks_path, params: { rank: { name: "founding member" } }
    assert_response :unprocessable_content
  end

  test "special ranks must be removed explicitly and confer no role" do
    sign_in(@owner)
    other = Rank.create!(name: "Historian")
    post assign_admin_rank_path(@starter), params: { member_name: @member.name }
    assert_response :unprocessable_content
    suspended = create_member(name: "Visitor", suspended_at: Time.current)
    post assign_admin_rank_path(@special), params: { member_name: suspended.name }
    assert_response :see_other
    assert_nil suspended.reload.rank_id
    post assign_admin_rank_path(@special), params: { member_name: "wILLoW", role: "owner", rank_id: other.id }
    assert_redirected_to edit_admin_rank_path(@special)
    assert_equal @special, @member.reload.rank
    assert_equal "member", @member.role
    follow_redirect!
    assert_select "button[aria-label='Remove rank from Willow']"
    post assign_admin_rank_path(other), params: { member_name: @member.name }
    assert_response :conflict
    assert_select "[role=alert] a[href=?]", edit_admin_rank_path(@special)
    post assign_admin_rank_path(@special), params: { member_name: @member.name }
    assert_response :conflict
    patch admin_rank_path(@special), params: { rank: { minimum_posts: "5" } }
    assert_response :unprocessable_content
    assert @special.reload.special?
    delete remove_admin_rank_path(other, @member)
    assert_response :not_found
    assert_equal @special, @member.reload.rank
    delete remove_admin_rank_path(@special, @member)
    assert_response :see_other
    assert_nil @member.reload.rank_id
    patch admin_rank_path(@special), params: { rank: { minimum_posts: "5" } }
    assert_response :see_other
    assert_equal 5, @special.reload.minimum_posts
  end

  test "deletion requires an exact name and preserves member accounts" do
    sign_in(@owner)
    @member.update!(rank: @special)
    delete admin_rank_path(@special), params: { confirm_name: "other" }
    assert_response :see_other
    assert_equal @special, @member.reload.rank
    delete admin_rank_path(@special), params: { confirm_name: @special.name }
    assert_redirected_to admin_ranks_path
    refute Rank.exists?(@special.id)
    assert_nil @member.reload.rank_id
    assert @member.login_allowed?
  end
end
