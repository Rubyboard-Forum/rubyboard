require "test_helper"

class SanctionsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @member = create_member(name: "Aster")
    @reason = "Private evidence regarding Aster"
    sign_in(@owner)
  end

  test "a timed restriction revokes all devices and challenges and expires without a job" do
    device = open_session
    device.sign_in(@member)
    open_session.sign_in(@member)
    assert_equal 2, @member.sessions.count
    token = @member.issue_recovery_token!
    @member.update_column(:pending_challenge_digest, "pending")
    forum = Category.create!(name: "Club").forums.create!(name: "Talk")
    topic = forum.start_topic(@owner, "Flowers", "Do you grow asters?")
    TopicFollow.create!(topic: topic, member: @member, kind: "subscription")

    get admin_sanctions_path, params: { member_name: "aster" }
    assert_redirected_to admin_sanction_path(@member)
    follow_redirect!
    revision = css_select("input[name=revision]").first["value"]
    post apply_admin_sanction_path(@member), params: { revision:, reason: @reason, duration: "15" }
    assert_redirected_to admin_sanction_path(@member)
    assert @member.reload.suspended?
    assert_in_delta 15.minutes, @member.suspended_until - Time.current, 2
    assert_empty @member.sessions
    assert_nil @member.pending_challenge_digest
    assert_nil @member.reset_nonce
    assert_not @member.login_allowed?
    assert_not Member.recoverable.exists?(@member.id)
    assert_equal [@member], Member.restricted.to_a
    assert_no_difference "Alert.count" do
      topic.posts.create!(member: @owner, body: "New seedlings")
    end
    device.get sessions_path
    device.assert_redirected_to new_session_path
    device.sign_in(@member)
    device.assert_response :unprocessable_content
    assert_not_includes device.response.body, @reason

    get admin_sanctions_path
    assert_select ".sanction-record a[href=?]", admin_sanction_path(@member)
    get admin_sanction_path(@member)
    assert_select ".sanction-reason", text: @reason
    assert_not_includes Sanction.sole.reason_before_type_cast, @reason
    assert_equal @owner, Sanction.sole.actor
    assert_equal "[FILTERED]", ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      .filter("reason" => @reason).fetch("reason")

    travel 16.minutes
    assert @member.reload.login_allowed?
    assert Member.unsuspended.exists?(@member.id)
    assert_not Member.restricted.exists?(@member.id)
    assert Member.recoverable.exists?(@member.id)
    assert_nil Member.recovery_for(token)
    assert_difference "Alert.count", 1 do
      topic.posts.create!(member: @owner, body: "More news")
    end
    device.sign_in(@member)
    device.assert_redirected_to root_path
    @member.update!(suspended_at: Time.current)
    assert_nil @member.reload.suspended_until
    assert @member.suspended?
    patch lift_admin_sanction_path(@member), params: { revision: Sanction.revision(@member), reason: "Lift legacy block" }
    assert_redirected_to admin_sanction_path(@member)
    assert @member.reload.login_allowed?
  end

  test "permanent bans need confirmation and cannot be undone by stale requests" do
    data = { revision: Sanction.revision(@member), duration: "ban", reason: @reason, confirm_name: @member.name }
    assert_no_difference "Sanction.count" do
      [{ confirm_name: "wrong" }, { duration: "31" }, { reason: " " }, { reason: "x" * 1001 }].each do |change|
        post apply_admin_sanction_path(@member), params: data.merge(change)
        assert_response :unprocessable_content
        assert @member.reload.login_allowed?
      end
    end
    post apply_admin_sanction_path(@member), params: data
    assert_response :see_other
    assert @member.reload.suspended?
    assert_nil @member.suspended_until
    post apply_admin_sanction_path(@member), params: data
    assert_response :conflict
    lift = { revision: Sanction.revision(@member), reason: "Appeal upheld" }
    patch lift_admin_sanction_path(@member), params: lift
    assert_response :see_other
    assert @member.reload.login_allowed?
    post apply_admin_sanction_path(@member), params: data
    assert_response :conflict
    post apply_admin_sanction_path(@member), params: data.merge(revision: Sanction.revision(@member))
    assert_response :see_other
    patch lift_admin_sanction_path(@member), params: lift
    assert_response :conflict
    assert @member.reload.suspended?
    assert_equal %w[ban lift ban], @member.sanctions.order(:id).pluck(:kind)
  end

  test "only owners can inspect and change restrictions and owners cannot be targeted" do
    visitor = open_session
    visitor.get admin_sanctions_path
    visitor.assert_redirected_to new_session_path
    visitor.sign_in(@member)
    visitor.get admin_sanction_path(@member)
    visitor.assert_response :forbidden
    data = { duration: "15", reason: @reason, revision: Sanction.revision(@member) }
    visitor.post apply_admin_sanction_path(@member), params: data
    visitor.assert_response :forbidden
    visitor.patch lift_admin_sanction_path(@member), params: data
    visitor.assert_response :forbidden
    post apply_admin_sanction_path(@owner), params: data.merge(revision: Sanction.revision(@owner))
    assert_response :forbidden
    get admin_sanction_path(Member.create!(name: "Sample"))
    assert_response :not_found
    @member.update!(role: "owner")
    assert_raises(ForumWrite::Forbidden) { Sanction.record!(actor: @owner, member: @member, **data) }
    assert_empty Sanction.all
  end

  test "email-free accounts can be suspended without disclosing the reason" do
    member = create_member(name: "Cedar", email: nil, verified_at: nil, email_less_status: "active")
    post apply_admin_sanction_path(member), params: { revision: Sanction.revision(member), duration: "60", reason: @reason }
    assert_redirected_to admin_sanction_path(member)
    assert member.reload.suspended?
    visitor = open_session
    visitor.get member_path(member)
    visitor.assert_response :success
    assert_not_includes visitor.response.body, @reason
    visitor.sign_in(@member)
    visitor.get admin_sanction_path(member)
    visitor.assert_response :forbidden
    assert_not_includes visitor.response.body, @reason
  end
end
