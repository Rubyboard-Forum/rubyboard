require "test_helper"

class ImportedHelpTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    ImportReference.create!(source: "river", kind: "forum", original_id: 1, local_id: @forum.id)
    @section = import(1, name: "Accounts")
    @document = import(1, sid: 1, name: "<b>Forum tips</b>", translation: 1,
      description: "See <a href='https://example.test/tips'>tips</a>",
      text: "\n<img src='https://example.test/image'>\n[b]Welcome[/b] & tips")
    @path = admin_imported_help_path("river")
  end

  test "help stays private to owners even when a member moderates a destination forum" do
    get @path
    assert_redirected_to new_session_path
    reader = create_member
    team = Group.create!(name: "Stewards")
    team.members << reader
    @forum.forum_grants.create!(group: team, audience: "group", can_view: true, can_read: true, can_moderate: true)
    sign_in reader
    get @path
    assert_response :forbidden
    refute_includes response.body, "Forum tips"
    get admin_import_audit_path("river")
    assert_response :forbidden
    refute_includes response.body, @path
  end

  test "owners open database text inline without rendering markup or publishing links" do
    sign_in @owner
    get admin_import_audit_path("river")
    assert_select "a[href=?]", @path, text: "Imported MyBB help"
    get @path
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".acp-menu a[aria-current=page][href=?]", admin_transfer_path
    assert_select ".acp-main a[href=?]", admin_import_audit_path("river")
    assert_select "p", /import skips language files/
    assert_select ".help-record", count: 2
    assert_select ".help-record[open]", count: 0
    assert_select ".help-record summary", /Document #1.+<b>Forum tips<\/b>/m
    assert_select ".help-record summary em", "Language pack"
    assert_select ".help-record summary b, .help-record pre img, .help-record pre a", count: 0
    assert_select ".help-record [href^='https:'], .help-record [src], .acp-main form:not([method=get])", count: 0
    assert_select ".help-record .help-flags", /Enabled 0.+Display order 8.+Use translation 1/m
    values = css_select(".help-record pre code").map(&:text)
    assert_equal [@document.fields["description"], @document.fields["document"]], values
    assert_select ".translation_missing", count: 0
  end

  test "document links use the same catalog and tolerate missing sections without borrowing another source" do
    import(1, catalog: "b" * 32, name: "Separate catalog")
    import(2, sid: 5, name: "Orphan")
    import(3, sid: 0, name: "Unassigned")
    import(5, catalog: "b" * 32, name: "Different section")
    import(5, source: "lake", name: "Same catalog on another board")
    import(5, source: "lake", catalog: "c" * 32, name: "Private elsewhere")
    sign_in @owner
    get @path, params: { kind: "document" }
    assert_select ".help-record", count: 3
    assert_select ".help-record p", /No matching section in this catalog \(SID 5\)/
    assert_select ".help-record p", /No matching section in this catalog \(SID 0\)/
    refute_match(/Same catalog on another board|Private elsewhere|Different section|Separate catalog/, response.body)
    section = admin_imported_help_path("river", catalog: "a" * 32, kind: "section", original_id: 1)
    assert_select "a[href=?]", section, text: "Section #1"
    get section
    assert_response :success
    assert_select ".help-record[open] summary", /Accounts/
    refute_match(/Separate catalog|Forum tips|Orphan/, response.body)
    get @path, params: { original_id: "1" }
    assert_select ".help-record", count: 3
    get @path, params: { catalog: "c" * 32 }
    assert_response :not_found
    refute_includes response.body, "Private elsewhere"
    get admin_imported_help_path("unknown")
    assert_response :not_found
  end

  test "the paged list and jump form retain catalog and kind with one page of stored text" do
    10.times { |n| import(n + 2, sid: 1, name: "Entry #{n}", text: "Content #{n}") }
    sign_in @owner
    filters = { kind: "document", catalog: "a" * 32 }
    get @path, params: filters
    assert_select ".help-record", count: 10
    assert_select ".help-filter option[selected]", "Documents (11)"
    assert_select ".page-jump input[name=kind][value=document]"
    assert_select ".page-jump input[name=catalog][value=?]", filters.fetch(:catalog)
    refute_includes response.body, "Content 9"
    last = admin_imported_help_path("river", **filters, page: 2)
    assert_select ".pages a[rel=next][href=?]", last
    get last
    assert_response :success
    assert_select ".help-record", count: 1
    assert_select ".help-record pre code", "Content 9"
    refute_includes response.body, "Content 8"
    get @path, params: { original_id: "65535" }
    assert_response :success
    assert_select "p", "No help entries match this search."
  end

  test "malformed filters never broaden a help review" do
    sign_in @owner
    [{ kind: ["section"] }, { kind: "other" }, { catalog: ["a" * 32] }, { catalog: "bad" }].each do |filters|
      get @path, params: filters
      assert_response :not_found
      refute_includes response.body, "Forum tips"
    end
    ["0", "65536", "1.5", ["1"]].each do |value|
      get @path, params: { original_id: value }
      assert_response :unprocessable_content
      assert_select "[role=status]", /from 1 to 65535/
      assert_select ".help-record", count: 0
    end
  end

  test "Spanish owners can review placeholders and empty fields without a forum audit" do
    import(2, source: "hill", catalog: "d" * 32, sid: 1, name: "", translation: 1)
    @owner.update!(locale: "es-ES")
    sign_in @owner
    get admin_imported_help_path("hill")
    assert_response :success
    assert_select "h1", "Ayuda importada de MyBB"
    assert_select "p", /omite los archivos de idioma/
    assert_select ".help-record[open] summary", /Documento n.º 2.+Sin título/m
    assert_select ".help-record summary em", "Paquete de idioma"
    assert_select ".help-record p em", count: 2, text: "Campo vacío"
    assert_select "a[href=?]", admin_import_audit_path("hill"), count: 0
    assert_select ".translation_missing", count: 0
  end

  private

  def import(id, name:, source: "river", catalog: "a" * 32, sid: nil, translation: 0, description: "", text: "")
    fields = { "name" => name, "description" => description, "usetranslation" => translation,
      "enabled" => 0, "disporder" => 8 }
    fields.merge!("sid" => sid, "document" => text) if sid
    ImportedHelpRecord.import!({ "type" => "help_record", "engine" => "mybb18", "catalog" => catalog,
      "kind" => sid ? "document" : "section", "id" => id, "fields" => fields,
      "language_pack" => translation != 0 }, source: source)
  end
end
