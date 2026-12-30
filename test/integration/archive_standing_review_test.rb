require "test_helper"

class ArchiveStandingReviewTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @newcomer = archived("club", 47, "newcomer", "phpbb33", { "user_warnings" => 2, "user_new" => 1, "user_birthday" => "31-12-1970", "user_jabber" => "private-jabber@example.test" },
      { "new_member_post_limit" => 5, "warnings_expire_days" => 90 })
    @ordinary = archived("club", 48, "ordinary", "phpbb33", { "user_warnings" => 0, "user_new" => 0 })
    @warning = archived("workshop", 47, "warning", "smf21", { "warning" => 75 },
      { "warning_watch" => 30, "warning_moderate" => 40, "warning_mute" => 60, "warning_enable" => 1, "warning_decrement" => 5 })
    sign_in(@owner)
  end

  test "historical standing filter shows only held pending accounts and respects source lookup" do
    get admin_archive_identities_path, params: { standing_review: "1" }
    assert_response :success
    assert_select "input[name=standing_review][type=checkbox][checked]"
    assert_select ".acp-main details.panel > summary.bar", count: 2
    assert_select ".acp-main details.panel > summary.bar", /newcomer/
    assert_select ".acp-main details.panel > summary.bar", /warning/
    assert_select ".archive-standing h3", "Original account standing"
    assert_select ".archive-standing dt", "New member"
    assert_select ".archive-standing dd", "Yes (1)"
    assert_select ".archive-standing dt", "New-member post limit"
    assert_select ".archive-standing dd", "5"
    assert_select ".archive-standing strong", "New-member restrictions may apply."
    assert_select ".archive-standing strong", "The historical warning score reached a restriction threshold."
    assert_select ".archive-standing dt", "Mute threshold (%)"
    assert_select ".archive-standing dd", "60"
    assert_select ".archive-standing dd", "75"
    assert_not_includes response.body, "private-contact@example.test"
    assert_not_includes response.body, "private-jabber@example.test"
    assert_not_includes response.body, "31-12-1970"
    assert_not_includes response.body, "user_warnings"
    assert_select "form[action=?]", admin_archive_identity_path(@newcomer), count: 0

    get admin_archive_identities_path, params: { standing_review: "1", source: "workshop", original_id: "47" }
    assert_response :success
    assert_select ".acp-main details.panel > summary.bar", count: 1
    assert_select ".archive-standing dt", "Warning percentage"
    assert_select ".archive-standing strong", "The historical warning score reached a restriction threshold."
    assert_select "select[name=source] option[selected]", "workshop"
    assert_select "a[href=?]", admin_archive_identities_path, text: "Clear filters"

    get admin_archive_identities_path, params: { standing_review: "1", original_id: "48" }
    assert_response :success
    assert_select ".acp-main details.panel", count: 0
    assert_includes response.body, "No matching imported accounts found."
    get admin_archive_identities_path, params: { original_id: "48" }
    assert_select ".archive-standing dd", "0"
    assert_select "form[action=?]", admin_archive_identity_path(@ordinary)

    patch admin_archive_identity_path(@newcomer), params: { proof: "1", standing: "1", current_password: "correct horse battery staple" }
    assert_redirected_to admin_archive_identities_path
    assert_nil @newcomer.reload.claim_digest
    assert_nil @newcomer.claimed_at
  end

  test "Spanish displays consent and posting flags as historical reasons and localized dates" do
    @owner.update!(locale: "es-ES")
    posting = archived("myforum", 49, "posting", "mybb18", {
      "warningpoints" => 0, "moderateposts" => 1, "moderationtime" => 1.day.ago.to_i,
      "suspendposting" => 0, "suspensiontime" => 0, "coppauser" => 0
    }, { "enablewarningsystem" => 1, "maxwarningpoints" => 10, "coppa" => "enabled" })
    consent = archived("myforum", 50, "consent", "mybb18", {
      "warningpoints" => 0, "moderateposts" => 0, "moderationtime" => 0,
      "suspendposting" => 0, "suspensiontime" => 0, "coppauser" => 1
    }, { "coppa" => "deny" })
    get admin_archive_identities_path, params: { standing_review: "1", source: "myforum" }
    assert_response :success
    assert_select ".archive-standing h3", text: "Estado original de la cuenta", count: 2
    assert_select ".archive-standing dt", "Los mensajes requieren moderación"
    assert_select ".archive-standing dd", "Sí (1)"
    assert_select ".archive-standing dd", "Sin fecha registrada"
    assert_select ".archive-standing dd", "Impedir el registro"
    assert_select ".archive-standing strong", "Una restricción de consentimiento original requiere revisión."
    assert_select ".archive-standing strong", "Las restricciones históricas de publicación requieren revisión."
    assert_select "label.lock-topic", "Estado de la cuenta pendiente de revisión"
    assert_select ".translation_missing", count: 0
    [posting, consent].each do |identity|
      assert_select "form[action=?]", admin_archive_identity_path(identity), count: 0
      assert_includes identity.claim_holds, :source_standing
    end
  end

  test "standing review is private to owners and claimed identities show no standing data" do
    @ordinary.update_columns(claimed_at: Time.current)
    @ordinary.reference.update!(kind: "claimed_author")
    get admin_archive_identities_path, params: { source: "club", original_id: "48" }
    assert_response :success
    assert_select ".archive-standing", count: 0
    delete session_path
    sign_in(create_member(name: "Moderator"))
    get admin_archive_identities_path, params: { standing_review: "1", source: "club" }
    assert_response :forbidden
    assert_not_includes response.body, "Original account standing"
    delete session_path
    get admin_archive_identities_path, params: { standing_review: "1" }
    assert_redirected_to new_session_path
  end

  test "pagination keeps the SQL standing scope and original source" do
    20.times do |index|
      archived("club", 100 + index, "held#{index}", "phpbb33", { "user_warnings" => 1, "user_new" => 0 })
    end
    get admin_archive_identities_path, params: { source: "club", standing_review: "1" }
    assert_response :success
    assert_select ".acp-main details.panel > summary.bar", count: 20
    assert_select ".pages a[rel=next][href=?]", admin_archive_identities_path(page: 2, source: "club", standing_review: "1")
    assert_select ".page-jump input[name=standing_review][value=1]"
    get admin_archive_identities_path, params: { source: "club", standing_review: "1", page: 2 }
    assert_select ".acp-main details.panel > summary.bar", count: 1
    assert_select "input[name=standing_review][type=checkbox][checked]"
  end

  private

  def archived(source, id, handle, engine, values, context = {})
    member = Member.create!(name: handle, suspended_at: Time.current)
    fields = { "engine" => engine, "values" => values, "context" => context }
    identity = ArchiveIdentity.create!(member: member, status: "active", contact: "private-contact@example.test",
      account_fields: fields)
    ImportReference.create!(kind: "author", source: source, original_id: id, local_id: member.id, original_name: handle)
    identity
  end
end
