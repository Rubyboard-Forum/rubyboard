require "test_helper"

class AccessSnapshotsReviewTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Angler")
    @category = Category.create!(name: "Club")
    @forum = @category.forums.create!(name: "Lake")
    ImportReference.create!(source: "river", kind: "forum", original_id: 7, local_id: @forum.id)
    @access = admin_import_access_path("river")
    @audit = admin_import_audit_path("river")
    @history = admin_imported_histories_path("river")
  end

  test "only an owner may see the private archive summary" do
    snapshot
    [@access, @audit, @history].each do |path|
      get path
      assert_redirected_to new_session_path
    end
    sign_in @reader
    [@access, @audit, @history].each do |path|
      get path
      assert_response :forbidden
      assert_not_includes response.body, "Archived permission snapshots"
    end
    team = Group.create!(name: "Review team")
    team.members << @reader
    @forum.forum_grants.create!(audience: "group", group: team, can_view: true, can_read: true, can_moderate: true)
    [@access, @audit, @history].each do |path|
      get path
      assert_response :forbidden
      assert_not_includes response.body, "Archived permission snapshots"
    end
  end

  test "access and audit summaries count snapshots instead of chunks and never load payloads" do
    first = snapshot(chunks: 3)
    snapshot(chunks: 2)
    snapshot(chunks: 2, engine: "smf21")
    chunk(origin: SecureRandom.hex(16), id: 2)
    snapshot(source: "ocean", origin: first)
    snapshot(expires_at: 1.day.ago)
    history(1)
    sign_in @owner

    statements = []
    listener = lambda do |*args|
      sql = args.last[:sql]
      statements << sql if sql.match?(/\ASELECT .* FROM "imported_histories"/i)
    end
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
      get @access
      assert_response :success
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_select "#archived-permissions strong", "3 snapshots"
      assert_select "#archived-permissions p", /SMF 2\.1, phpBB 3\.3/
      assert_select "#archived-permissions p", /grant no permissions and cannot establish current access/
      assert_select "#archived-permissions code", "bin/forum-move compare-access BEFORE RETURNED"
      assert_select "#archived-permissions code", "bin/forum-move review-access PACKAGE FILE"
      assert_no_match(/#{first}|Secret archive marker/, response.body)
      get @audit
      assert_response :success
      assert_select "a[href=?]", admin_import_access_path("river", anchor: "archived-permissions"), text: "Review archived permission snapshots (3)"
      assert_select ".access-snapshot-audit", /SMF 2\.1, phpBB 3\.3/
      assert_select "a[href=?]", @history, text: "Imported history (1)"
      assert_no_match(/#{first}|Secret archive marker/, response.body)
    end
    assert_match(/COUNT\(DISTINCT "imported_histories"\."origin"\)/i, statements.join)
    assert_no_match(/"imported_histories"\.(\*|"payload"|"actor_id"|"member_id")/, statements.join)
  end

  test "archive chunks cannot be browsed as ordinary history and paging is unaffected" do
    snapshot(chunks: 35)
    chunk(origin: SecureRandom.hex(16), id: 1, kind: "report_note")
    31.times { |id| history(id + 1) }
    sign_in @owner
    get @history, params: { kind: "report_note" }
    assert_response :success
    assert_select "article", count: 30
    assert_select "a[href=?]", @history, text: "All (31)"
    assert_select "a[aria-current=page]", text: "Report note (31)"
    assert_no_match(/access_snapshot|Secret archive marker/, response.body)
    next_page = admin_imported_histories_path("river", kind: "report_note", page: 2)
    assert_select "a[rel=next][href=?]", next_page
    get next_page
    assert_response :success
    assert_select "article", count: 1
    assert_not ImportedHistory.reviewable_kind?("access_snapshot")
    get @history, params: { kind: "access_snapshot" }
    assert_response :not_found
    assert_not_includes response.body, "Secret archive marker"
  end

  test "Spanish copy and access paging preserve the current member comparison" do
    @owner.update!(locale: "es-ES")
    snapshot(chunks: 3, engine: "smf21")
    25.times do |index|
      forum = @category.forums.create!(name: "Bay #{index}")
      ImportReference.create!(source: "river", kind: "forum", original_id: 100 + index, local_id: forum.id)
    end
    sign_in @owner
    get @access, params: { member_name: @reader.name }
    assert_response :success
    assert_select "html[lang=es-ES]"
    assert_select "#archived-permissions h2", "Copias históricas de permisos"
    assert_select "#archived-permissions strong", "1 copia de permisos"
    assert_select "#archived-permissions p", /No conceden permisos ni permiten comprobar el acceso actual/
    assert_select "#archived-permissions code", "bin/forum-move review-access PACKAGE FILE"
    assert_select "section[id^=original-forum]", count: 25
    path = admin_import_access_path("river", member_name: @reader.name, page: 2)
    assert_select "a[rel=next][href=?]", path
    get path
    assert_response :success
    assert_select "#archived-permissions strong", "1 copia de permisos"
    assert_select "section[id^=original-forum]", count: 1
    assert_select "input[name=member_name][value=Angler]"
    get @audit
    assert_select "a[href=?]", admin_import_access_path("river", anchor: "archived-permissions"), text: "Revisar copia histórica de permisos (1)"
    assert_select ".translation_missing", count: 0
  end

  test "empty and unrecognized profiles display safely" do
    sign_in @owner
    get @access
    assert_response :success
    assert_select "#archived-permissions p", "No archived permission snapshots for this import."
    get @audit
    assert_select ".access-snapshot-audit", count: 0
    snapshot(engine: "unknown_private_name")
    get @access
    assert_select "#archived-permissions strong", "1 snapshot"
    assert_select "#archived-permissions p", /Unknown source profile/
    assert_not_includes response.body, "unknown_private_name"
    get @audit
    assert_select ".access-snapshot-audit", /Unknown source profile/
    assert_not_includes response.body, "unknown_private_name"
  end

  private

  def snapshot(chunks: 1, origin: SecureRandom.hex(16), **attrs)
    chunks.times { |i| chunk(origin: origin, id: i + 1, **attrs) }
    origin
  end

  def chunk(origin:, id:, **attrs)
    ImportedHistory.create!({ source: "river", origin: origin, engine: "phpbb33", kind: "access_snapshot",
      original_table: "access_snapshot", original_id: id, payload: { data: { private_note: "Secret archive marker" } }.to_json }.merge(attrs))
  end

  def history(id)
    ImportedHistory.create!(source: "river", origin: "a" * 32, engine: "rubyboard", kind: "report_note",
      original_table: "report_events", original_id: id, payload: { data: { staff_note: "Private history" } }.to_json)
  end
end
