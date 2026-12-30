require "test_helper"

class ArchiveClaimsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @visitor = create_member(name: "Aria")
    @archive = Member.create!(name: "archive_1", suspended_at: Time.current)
    @identity = ArchiveIdentity.create!(member: @archive, status: "active", contact: @visitor.email, earlier_name: "Private former name")
    @reference = ImportReference.create!(kind: "author", source: "club", original_id: 47,
      local_id: @archive.id, original_name: @visitor.name)
    @proof = { proof: "1", standing: "1", current_password: "correct horse battery staple" }
    @password = "a brand new password"
  end

  test "only an owner can issue an account-specific code after review" do
    sign_in(@visitor)
    get admin_archive_identities_path
    assert_response :forbidden
    patch admin_archive_identity_path(@identity), params: @proof
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    get admin_archive_identities_path, params: { handle: "Aria" }
    assert_response :success
    assert_select "summary", /club #47/
    assert_not_includes response.body, @visitor.email
    [@proof.except(:proof), @proof.except(:standing), @proof.merge(current_password: "bad")].each do |bad|
      patch admin_archive_identity_path(@identity), params: bad
      assert_redirected_to admin_archive_identities_path
      assert_nil @identity.reload.claim_digest
    end
    patch admin_archive_identity_path(@identity), params: @proof
    assert_response :success
    code = css_select("#claim-code").first.text
    refute_equal code, @identity.reload.claim_digest
    delete session_path
    get new_archive_claim_path
    assert_response :ok
    post archive_claim_path, params: { claim_code: code, password: @password, password_confirmation: "mismatch" }
    assert_response :unprocessable_content
    post archive_claim_path, params: { claim_code: code, password: @password, password_confirmation: @password }
    assert_redirected_to new_session_path
    assert @archive.reload.login_allowed?
    assert_includes Member.directory, @archive
    assert_nil @archive.email
    refute @archive.staff?
    assert_equal @visitor, Member.find_by_login(@visitor.email)
    assert_nil @identity.reload.contact
    assert_nil @identity.earlier_name
    assert_equal "claimed_author", @reference.reload.kind
    assert_raises(ArchiveIdentity::Unavailable) { redeem(code) }
  end

  test "expiry, cancellation, rotation and changed standing invalidate the claim" do
    first = issue
    second = issue
    assert_raises(ArchiveIdentity::Unavailable) { redeem(first) }
    @identity.cancel!
    assert_raises(ArchiveIdentity::Unavailable) { redeem(second) }
    code = issue
    travel 31.minutes do
      assert_raises(ArchiveIdentity::Unavailable) { redeem(code) }
    end
    code = issue
    @archive.touch
    assert_raises(ArchiveIdentity::Unavailable) { redeem(code) }
    @identity.update!(status: "restricted")
    assert_raises(ArchiveIdentity::Unavailable) { issue }
    assert_not @archive.reload.login_allowed?
  end

  private

  def issue = @identity.issue!(@owner, @proof[:current_password])
  def redeem(code) = ArchiveIdentity.claim!(code, @password, @password)
end
