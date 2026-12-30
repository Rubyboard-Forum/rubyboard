require "test_helper"

class AdminReportReasonsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    ImportReference.create!(source: "river", kind: "forum", original_id: 1, local_id: @forum.id)
    @entry = mybb(0, "<lang:report_reason_rules>")
    @attributes = { label: "House rules", position: "42", require_details: "1", enabled: "1" }
  end

  test "only owners can inspect or change the list, even for forum moderators" do
    member = create_member
    group = Group.create!(name: "Stewards")
    group.members << member
    @forum.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true, can_moderate: true)
    get admin_imported_reasons_path
    assert_redirected_to new_session_path
    get admin_report_reasons_path
    assert_redirected_to new_session_path
    sign_in member
    reason = ReportReason.create!(label: "Board only")
    [admin_report_reasons_path, new_admin_report_reason_path, edit_admin_report_reason_path(reason),
      admin_imported_reasons_path, admin_imported_reason_path(@entry)].each do |path|
      get path
      assert_response :forbidden
      refute_match(/Board only|report_reason_rules/, response.body)
    end
    post admin_report_reasons_path, params: { report_reason: @attributes }
    assert_response :forbidden
    patch admin_report_reason_path(reason), params: { report_reason: @attributes.merge(lock_version: "0") }
    assert_response :forbidden
    post adopt_admin_imported_reason_path(@entry), params: { report_reason: @attributes, approved_id: @entry.id }
    assert_response :forbidden
    assert_equal ["Board only"], ReportReason.pluck(:label)
  end

  test "owners add, reorder, disable and re-enable choices without editing provenance" do
    sign_in @owner
    get admin_report_reasons_path
    assert_select ".acp-menu a[aria-current=page]", "Report reasons"
    assert_select "a[href=?]", admin_imported_reasons_path
    get new_admin_report_reason_path
    assert_select "#report_reason_enabled:not([checked])"
    post admin_report_reasons_path, params: { report_reason: @attributes.merge(imported_reason_record_id: @entry.id) }
    assert_response :see_other
    reason = ReportReason.sole
    assert_nil reason.imported_reason_record_id
    assert reason.enabled?
    assert reason.require_details?
    20.times { |i| ReportReason.create!(label: "Rule #{i}", position: 15) }
    get admin_report_reasons_path(page: 2)
    assert_select ".reason-row", count: 1, text: /House rules/
    get edit_admin_report_reason_path(reason)
    assert_select "#report_reason_lock_version[value='0']"
    patch admin_report_reason_path(reason), params: { report_reason: { lock_version: "0", position: "1", imported_reason_record_id: @entry.id } }
    follow_redirect!
    assert_select ".reason-row", count: 20
    assert_equal "House rules", css_select(".reason-row strong a").first.text
    assert_nil reason.reload.imported_reason_record_id
    patch admin_report_reason_path(reason), params: { report_reason: { lock_version: reason.lock_version, enabled: "0" } }
    assert_response :see_other
    assert_empty ReportReason.available
    patch admin_report_reason_path(reason), params: { report_reason: @attributes.merge(lock_version: reason.reload.lock_version) }
    assert_redirected_to admin_report_reasons_path(page: 2, anchor: "report_reason_#{reason.id}")
    assert_equal [reason], ReportReason.available
  end

  test "invalid labels, duplicate labels, missing and stale versions cannot replace a choice" do
    sign_in @owner
    reason = ReportReason.create!(label: "Crédito")
    ["CRÉDITO", "<strong>bold</strong>", " "].each do |label|
      post admin_report_reasons_path, params: { report_reason: @attributes.merge(label: label) }
      assert_response :unprocessable_content
      assert_select "[role=alert]"
    end
    reason.update!(label: "Updated")
    [nil, "0", "1a"].each do |version|
      patch admin_report_reason_path(reason), params: { report_reason: @attributes.merge(lock_version: version).compact }
      assert_response :conflict
      assert_select "#report_reason_label[value=Updated]"
      assert_select "#report_reason_lock_version[value='1']"
    end
    assert_equal ["Updated"], ReportReason.pluck(:label)
  end

  test "source filters and pagination survive review and adoption" do
    20.times { |i| mybb(i + 1, "Choice #{i}") }
    lake = mybb(1, "Lake only", source: "lake")
    sign_in @owner
    get admin_import_audit_path("river")
    assert_select "a[href=?]", admin_imported_reasons_path(source: "river")
    get admin_imported_reasons_path(source: "river")
    assert_select ".reason-row", count: 20
    refute_includes response.body, "Lake only"
    assert_select "a[rel=next][href=?]", admin_imported_reasons_path(page: 2, source: "river")
    listing = { page: 2, source: "river" }
    get admin_imported_reasons_path(listing)
    entry = ImportedReasonRecord.find_by!(origin_id: 20)
    assert_select "a[href=?]", admin_imported_reason_path(entry, listing), text: "Choice 19"
    get admin_imported_reason_path(entry, listing)
    assert_select "a[href=?]", admin_imported_reasons_path(listing)
    post adopt_admin_imported_reason_path(entry, listing), params: { approved_id: entry.id, report_reason: @attributes }
    assert_redirected_to admin_imported_reason_path(entry, listing)
    get admin_imported_reasons_path(source: "bad")
    assert_response :not_found
    get admin_imported_reasons_path, params: { source: ["river"] }
    assert_response :not_found
    get admin_imported_reason_path(lake, source: "river")
    assert_response :not_found
    post adopt_admin_imported_reason_path(lake, source: "river"), params: { approved_id: lake.id, report_reason: @attributes }
    assert_response :not_found
    assert_equal [entry.id], ReportReason.pluck(:imported_reason_record_id)
  end

  test "copying requires explicit approval of the selected reason and a valid label, never auto-enables" do
    sign_in @owner
    path = adopt_admin_imported_reason_path(@entry)
    get admin_imported_reason_path(@entry)
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select "h2", /MyBB 1\.8 #0/
    assert_select "dt", text: "Details required"
    assert_select "dd", text: /Yes \(1\)/
    assert_select "dt", text: "Display order"
    assert_select "dd", @entry.original_label
    assert_select "dd", @entry.catalog
    assert_select "#report_reason_label[value=?]", "Breaks Forum Rules"
    assert_select "#report_reason_require_details[checked]"
    assert_select "#report_reason_enabled:not([checked])"
    assert_select "#approved_id[required]:not([checked])"
    [nil, @entry.id + 1].each do |id|
      post path, params: { approved_id: id, report_reason: @attributes }
      assert_response :unprocessable_content
      assert_select "#report_reason_label[value=?]", "House rules"
    end
    post path, params: { approved_id: @entry.id, report_reason: @attributes.except(:label) }
    assert_response :unprocessable_content
    assert_empty ReportReason.all
    post path, params: { approved_id: @entry.id, report_reason: @attributes.except(:enabled) }
    follow_redirect!
    reason = ReportReason.sole
    assert_select "a[href=?]", edit_admin_report_reason_path(reason), text: "House rules"
    assert_select "#approved_id", count: 0
    assert_not reason.enabled?
    assert reason.require_details?
    assert_equal @entry.id, reason.imported_reason_record_id
    post path, params: { approved_id: @entry.id, report_reason: @attributes.merge(label: "Another") }
    assert_response :conflict
    assert_equal ["House rules"], ReportReason.pluck(:label)
    assert_equal "<lang:report_reason_rules>", @entry.reload.original_label
  end

  test "non-post and unknown MyBB scopes remain private, even with direct confirmation" do
    sign_in @owner
    ["profile", "post,plugin"].each_with_index do |scope, i|
      item = mybb(i + 1, "<b>Inert</b>", applies: scope)
      get admin_imported_reason_path(item)
      assert_select "dd", "<b>Inert</b>"
      assert_select "dd", scope
      assert_select "dd b, #approved_id", count: 0
      post adopt_admin_imported_reason_path(item), params: { approved_id: item.id, report_reason: @attributes }
      assert_response :not_found
    end
    assert_empty ReportReason.all
  end

  test "phpBB text remains escaped with a bounded preview and separate full download, never list chunks" do
    sign_in @owner
    text = "<b>Archive</b>" + ("x" * 800) + "trailing"
    item = imported("phpbb33", 0, { "reason_title" => "OTHER", "reason_description" => text, "reason_order" => 5 })
    part = imported("phpbb33", 1, { "reason_id" => 0, "part" => 1, "text" => "Hidden" }, kind: "description")
    get admin_imported_reason_path(item)
    assert_select "dd", /<b>Archive<\/b>/
    assert_select "dd b", count: 0
    assert_select "#report_reason_label[value=Other]"
    assert_select "#report_reason_require_details[checked]"
    refute_includes response.body, "trailing"
    assert_select "a[href=?]", admin_reason_text_path(id: item.id)
    get admin_imported_reasons_path
    assert_select ".reason-row", count: 2
    get admin_imported_reason_path(part)
    assert_response :not_found
    post adopt_admin_imported_reason_path(part), params: { approved_id: part.id, report_reason: @attributes }
    assert_response :not_found
  end

  test "Spanish owners must review enabled RubyBoard choices before use" do
    @owner.update!(locale: "es-ES")
    sign_in @owner
    item = imported("rubyboard", 1, { "label" => "Falta de respeto", "enabled" => 1, "require_details" => 1, "position" => 8 })
    get admin_imported_reason_path(item)
    assert_select ".acp-menu a[aria-current=page]", "Motivos de denuncia"
    assert_select "h1", "Motivos de denuncia importados"
    assert_select "#report_reason_label[value=?]", "Falta de respeto"
    assert_select "#report_reason_enabled:not([checked])"
    assert_select "#report_reason_position[value='8']"
    post adopt_admin_imported_reason_path(item), params: { approved_id: item.id, report_reason: @attributes.merge(position: "-1") }
    assert_select "[role=alert]", /Orden debe estar entre/
    refute_match(/translation_missing|Translation missing/, response.body)
    assert_empty ReportReason.all
  end

  private

  def mybb(id, title, source: "river", applies: "post,profile")
    imported("mybb18", id, { "title" => title, "appliesto" => applies, "extra" => 1, "disporder" => 5 }, source: source)
  end

  def imported(engine, id, fields, source: "river", kind: "reason")
    catalog = { "mybb18" => "a", "phpbb33" => "b", "rubyboard" => "c" }.fetch(engine) * 32
    ImportedReasonRecord.import!({ "type" => "reason_record", "catalog" => catalog,
      "engine" => engine, "kind" => kind, "id" => id, "fields" => fields }, source: source)
  end
end
