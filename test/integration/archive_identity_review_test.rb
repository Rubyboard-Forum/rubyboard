require "test_helper"

class ArchiveIdentityReviewTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @identity = archived("club", 47, "archive_1", "Aria")
    @other = archived("workshop", 47, "archive_2", "Aria")
    @guest = archived("club", 48, "archive_3", "Guest Writer", status: "guest")
    @forum = Forum.create!(category: Category.create!(name: "Club"), name: "Private forum")
    ImportReference.create!(kind: "forum", source: "club", original_id: 1, local_id: @forum.id)
    sign_in(@owner)
  end

  test "exact source account number separates identical names and numbers from different boards" do
    get admin_archive_identities_path, params: { original_id: "47" }
    assert_response :success
    assert_select "summary", /club #47/
    assert_select "summary", /workshop #47/

    get admin_archive_identities_path, params: { source: "club", original_id: "47", handle: "aria" }
    assert_response :success
    assert_select "summary", /club #47/
    assert_select "summary", { text: /workshop #47/, count: 0 }
    assert_select "details[open]"
    assert_select "form[action='#{admin_archive_identity_path(@identity)}']"
    assert_select "a[href='#{admin_import_audit_path('club')}']", text: "Review source access"
    assert_select "select[name=source] option[selected]", text: "club"
    assert_select "input[name=original_id][value='47']"
    assert_not_includes response.body, "private-contact@example.test"

    get admin_archive_identities_path, params: { source: "workshop", handle: "ARCHIVE_2" }
    assert_response :success
    assert_select "summary", /workshop #47/
    assert_select "summary", { text: /club #47/, count: 0 }
    assert_select "a[href='#{admin_import_audit_path('workshop')}']", count: 0
  end

  test "exact number can identify an already claimed account or guest without offering another claim" do
    code = @identity.issue!(@owner, "correct horse battery staple")
    ArchiveIdentity.claim!(code, "new fixture password", "new fixture password")
    get admin_archive_identities_path
    assert_select "summary", { text: /club #47|club #48/, count: 0 }

    get admin_archive_identities_path, params: { source: "club", original_id: "47" }
    assert_response :success
    assert_select "summary", /club #47/
    assert_select "li", "This account has already been claimed."
    assert_select "form[action='#{admin_archive_identity_path(@identity)}']", count: 0

    get admin_archive_identities_path, params: { source: "club", original_id: "48" }
    assert_response :success
    assert_select "summary", /club #48/
    assert_select "li", /anonymous or a guest/
    assert_select "form[action='#{admin_archive_identity_path(@guest)}']", count: 0
  end

  test "filters reject invalid source or number without broadening the results" do
    [{ source: "missing" }, { source: ["club"] }, { original_id: "0" }, { original_id: "47x" },
      { original_id: "9223372036854775808" }, { original_id: ["47"] }].each do |filters|
      get admin_archive_identities_path, params: filters
      assert_response :unprocessable_content
      assert_select "summary", { text: /club #47|workshop #47/, count: 0 }
    end
  end

  test "source lookup page navigation keeps the source filter" do
    21.times { |index| archived("club", 100 + index, "camera#{index}", "Reader #{index}") }
    get admin_archive_identities_path, params: { source: "club", page: 2 }
    assert_response :success
    assert_select "summary", text: /club #\d+/, count: 2
    assert_select "summary", { text: /workshop/, count: 0 }
    assert_select "input[type=hidden][name=source][value=club]"
    assert_select "a[rel=prev][href*='source=club']"
  end

  test "group grants, historical restrictions, and a source hold explain why a claim cannot proceed" do
    @identity.update!(status: "restricted")
    member = @identity.member
    foreign = Group.create!(name: "Existing reviewers")
    imported = Group.create!(name: "Imported readers")
    ImportReference.create!(source: "club", kind: "group", original_id: 8, local_id: imported.id)
    [foreign, imported].each { |group| Membership.insert!({ member_id: member.id, group_id: group.id }) }
    @forum.forum_grants.create!(audience: "group", group: imported, can_view: true, can_read: true)
    Sanction.create!(member: member, actor: @owner, kind: "lift", reason: "Synthetic private restriction reason")
    event = ModerationEvent.create!(actor: @owner, forum: @forum, target_type: "Post", target_id: 1,
      action: "forum_ban", reason: "Synthetic private ban reason")
    ForumBan.create!(member: member, forum: @forum, moderation_event: event, expires_at: 1.day.ago)
    member.update_columns(suspended_until: 1.hour.from_now)
    expected = %i[source_restricted dated_restriction sanction_history forum_ban_history outside_groups group_grants]
    assert_equal expected.to_set, @identity.reload.claim_holds.to_set
    assert_not @identity.eligible?
    assert_raises(ArchiveIdentity::Unavailable) { @identity.issue!(@owner, "correct horse battery staple") }

    get admin_archive_identities_path, params: { source: "club", original_id: "47" }
    assert_response :success
    expected.each { |hold| assert_select "li", I18n.t("archive_accounts.holds.#{hold}") }
    assert_select "a[href='#{edit_admin_group_path(foreign)}']", text: foreign.name
    assert_select "a[href='#{edit_admin_group_path(imported)}']", text: imported.name
    assert_select "a[href='#{admin_permissions_path}']", text: "Review permissions"
    assert_select "a[href='#{admin_sanctions_path}']", text: "Review account restrictions"
    assert_select "a[href='#{forum_bans_path}']", text: "Review active posting bans"
    assert_select "form[action='#{admin_archive_identity_path(@identity)}']", count: 0
    assert_not_includes response.body, "Synthetic private restriction reason"
    assert_not_includes response.body, "Synthetic private ban reason"
  end

  test "credentials, missing references, and a changed issued code remain held without displaying secrets" do
    member = @identity.member
    code = @identity.issue!(@owner, "correct horse battery staple")
    travel 1.second do
      member.update_columns(password_digest: "fixture-hidden-digest", email: "secret@example.test", verified_at: Time.current,
        email_less_status: "active", role: "owner", suspended_at: nil, updated_at: Time.current)
      get admin_archive_identities_path, params: { source: "club", original_id: "47" }
      assert_response :success
      assert_select "li", /owner privileges/
      assert_select "li", /already has a password/
      assert_select "li", /email or verification record/
      assert_select "li", /email-less sign-in record/
      assert_select "p", /account changed since review/
      assert_select "form[action='#{admin_archive_identity_path(@identity)}'] input[name=_method][value=delete]"
      assert_not_includes response.body, "fixture-hidden-digest"
      assert_not_includes response.body, "secret@example.test"
      assert_not_includes response.body, code
    end
    @identity.cancel!
    orphan = archived("club", 99, "missingref", "Original name")
    ImportReference.find_by!(kind: "author", local_id: orphan.member_id).destroy!
    get admin_archive_identities_path, params: { handle: "missingref" }
    assert_response :success
    assert_select "summary", /Original account number unavailable/
    assert_select "li", "A positive original account number is missing."
    assert_not orphan.eligible?
  end

  test "lookup and hold explanations use the member's language" do
    @owner.update!(locale: "es-ES")
    @identity.update!(status: "unknown")
    get admin_archive_identities_path, params: { source: "club", original_id: "47" }
    assert_response :success
    assert_select "h1", "Cuentas importadas"
    assert_select "label[for=original_id]", "Número de cuenta original"
    assert_select "li", /Se desconoce el estado de la cuenta original/
    assert_not_includes response.body, "Translation missing"
  end

  test "conflicting original identity references cannot issue a claim" do
    ImportReference.create!(kind: "author", source: "workshop", original_id: 50, local_id: @identity.member_id, original_name: "Other alias")
    get admin_archive_identities_path, params: { source: "club", original_id: "47" }
    assert_response :success
    assert_select "li", /Multiple original account references/
    assert_select "form[action='#{admin_archive_identity_path(@identity)}']", count: 0
    assert_raises(ArchiveIdentity::Unavailable) { @identity.issue!(@owner, "correct horse battery staple") }
  end

  test "queue hold checks batch membership and restriction lookups" do
    8.times { |index| archived("club", 200 + index, "grouped#{index}", "Reader #{index}") }
    group = Group.create!(name: "Draft group")
    identities = ArchiveIdentity.pending.includes(:member).to_a
    identities.each { |identity| Membership.insert!({ member_id: identity.member_id, group_id: group.id }) }
    queries = []
    capture = ->(*args) { queries << args.last[:sql] }
    holds = nil
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      holds = ArchiveIdentity.claim_holds_for(identities)
    end
    assert holds.values.all? { |reasons| reasons.include?(:outside_groups) }
    %w[memberships sanctions forum_bans forum_grants].each do |table|
      assert_equal 1, queries.count { |sql| sql.include?(%Q[FROM "#{table}"]) }, "Repeated #{table} lookup"
    end
    assert_equal 2, queries.count { |sql| sql.include?('FROM "import_references"') }
  end

  private

  def archived(source, id, handle, original, status: "active")
    member = Member.create!(name: handle, suspended_at: Time.current)
    identity = ArchiveIdentity.create!(member: member, status: status, contact: "private-contact@example.test")
    ImportReference.create!(kind: "author", source: source, original_id: id, local_id: member.id, original_name: original)
    identity
  end
end
