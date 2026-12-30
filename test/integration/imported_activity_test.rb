require "test_helper"

class ImportedActivityTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    ImportReference.create!(source: "river", kind: "forum", original_id: 1, local_id: @forum.id)
    @path = admin_imported_activity_path("river")
    @csv = admin_download_imported_activity_path("river", "a" * 32)
  end

  test "only an owner may inspect or download an archive, including in a moderated forum" do
    daily(1, "2024-01-30")
    [@path, @csv].each do |url|
      get url
      assert_redirected_to new_session_path
    end
    member = create_member
    team = Group.create!(name: "Stewards")
    team.members << member
    @forum.forum_grants.create!(group: team, audience: "group", can_view: true, can_read: true, can_moderate: true)
    sign_in member
    [@path, @csv].each do |url|
      get url
      assert_response :forbidden
      refute_includes response.body, "2024-01-30"
      assert_nil response.headers["Content-Disposition"]
    end
  end

  test "review uses SMF daily values, labels invalid dates and stays separate from live totals" do
    sign_in @owner
    get admin_import_audit_path("river")
    assert_select "a[href=?]", @path, count: 0
    get @path
    assert_response :not_found
    assert_no_difference ["Member.count", "Topic.count", "Post.count"] do
      daily(1, "0000-00-00")
      daily(2, "2023-02-29")
      daily(3, "2024-02-29", hits: 150)
      get admin_import_audit_path("river")
      assert_select "a[href=?]", @path, text: "Imported statistics"
      get @path
    end
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".acp-menu a[aria-current=page][href=?]", admin_transfer_path
    assert_select "a[href=?]", admin_import_audit_path("river")
    assert_select "#statistics h2", "SMF 2.0 · Daily activity"
    assert_select ".activity-key code", "a" * 32
    assert_select ".activity-key a[href=?][download]", @csv, text: "Download CSV (3 rows)"
    assert_select ".activity-copies", count: 0
    assert_select ".activity-table tbody tr", count: 3
    assert_select ".activity-table tbody tr:first-child th", "2024-02-29"
    assert_select ".activity-table tbody tr:first-child td", /Page hits\s*150/
    assert_select ".activity-table tbody tr:nth-child(2) th", "2023-02-29 (invalid date)"
    assert_select ".activity-table tbody tr:last-child th", "0000-00-00 (invalid date)"
    assert_select ".translation_missing", count: 0
  end

  test "MyBB snapshots retain timestamps and exact per-row totals including zero, with no summed row" do
    totals(1, 0, posts: 231)
    totals(2, 1_704_067_200, posts: 308)
    sign_in @owner
    get @path
    assert_response :success
    assert_select "#statistics h2", "MyBB 1.8 · Board totals"
    assert_select ".activity-key p", /Adding the rows/
    assert_select ".activity-table tbody tr", count: 2
    assert_select ".activity-table tbody tr:first-child th", /2024-01-01 00:00:00 UTC/
    assert_select ".activity-table tbody tr:first-child td:last-child", /308/
    assert_select ".activity-table tbody tr:last-child th", /Missing timestamp/
    assert_select ".activity-table tbody tr:last-child code", "dateline 0"
    assert_select ".activity-table tbody tr:last-child td:last-child", /231/
    refute_includes css_select(".activity-table").first.text, "539"
    get admin_download_imported_activity_path("river", "b" * 32)
    assert_response :success
    assert_equal "dateline,numusers,numthreads,numposts\r\n1704067200,10,20,308\r\n0,10,20,231\r\n", response.body
  end

  test "latest observations remain grouped by kind with exact selected source and catalog" do
    totals(1, 1_704_067_200)
    daily(2, "2025-01-01")
    daily(1, "2020-12-10")
    daily(1, "2021-06-02", catalog: "c" * 32, engine: "smf21")
    daily(1, "2027-12-31", source: "lake", catalog: "d" * 32)
    sign_in @owner
    get @path
    assert_response :success
    assert_select ".activity-copies h3", "Latest day in each SMF copy"
    assert_select ".activity-copies h3", "Latest totals in each MyBB copy"
    assert_select ".activity-copy", count: 3
    assert_select ".activity-copy a[aria-current=page] code", "a" * 32
    assert_select ".activity-copy a", text: /2020-12-10/, count: 0
    assert_select ".activity-key code", "a" * 32
    refute_includes response.body, "2027-12-31"
    refute_includes response.body, "d" * 32
    get @path, params: { catalog: "c" * 32 }
    assert_select "#statistics h2", "SMF 2.1 · Daily activity"
    assert_select ".activity-table tbody tr", count: 1
    assert_select ".activity-table tbody th", "2021-06-02"
    get admin_download_imported_activity_path("river", "d" * 32)
    assert_response :not_found
    assert_nil response.headers["Content-Disposition"]
    ["d" * 32, ["a" * 32], "absent"].each do |invalid|
      get @path, params: { catalog: invalid }
      assert_response :not_found
      refute_includes response.body, "2020-12-10"
    end
  end

  test "pagination keeps the selection and CSV includes every row newest first across batches" do
    first = Date.new(2024, 1, 1)
    205.times { |i| daily(i + 1, (first + i).iso8601, hits: i) }
    totals(1, 1_704_067_200)
    sign_in @owner
    get @path, params: { catalog: "a" * 32 }
    assert_select ".activity-table tbody tr", count: 25
    assert_select ".activity-table tbody tr:first-child th", (first + 204).iso8601
    assert_select ".page-jump input[name=catalog][value=?]", "a" * 32
    last = admin_imported_activity_path("river", catalog: "a" * 32, page: 9)
    assert_select ".pages a[href=?]", last
    get last
    assert_select ".activity-table tbody tr", count: 5
    assert_select ".activity-table tbody tr:last-child th", first.iso8601
    get @csv, params: { page: 9 }
    assert_response :success
    assert_equal "text/csv", response.media_type
    assert_includes response.headers["Cache-Control"], "private"
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_includes response.headers["Content-Disposition"], "attachment"
    assert_includes response.headers["Content-Disposition"], "rubyboard-smf20-#{"a" * 32}.csv"
    lines = response.body.lines(chomp: true)
    assert_equal "date,hits,topics,posts,registers,most_on", lines.shift
    assert_equal 205.times.reverse_each.map { |i| "#{(first + i).iso8601},#{i},3,4,5,6" }, lines
    assert lines.all? { |line| line.match?(/\A\d{4}-\d{2}-\d{2}(,\d+){5}\z/) }
  end

  test "Spanish review distinguishes daily counts from saved totals and labels missing dates" do
    @owner.update!(locale: "es-ES")
    daily(1, "0000-00-00")
    totals(1, 0)
    sign_in @owner
    get @path, params: { catalog: "a" * 32 }
    assert_select "h1", "Estadísticas importadas"
    assert_select ".activity-table tbody th", /fecha no válida/
    assert_select ".activity-key a[href=?][download]", @csv, text: "Descargar CSV (1 fila)"
    assert_select ".activity-copies h3", "Último día de cada copia de SMF"
    assert_select ".translation_missing", count: 0
    get @path, params: { catalog: "b" * 32 }
    assert_select "#statistics h2", /Totales del foro/
    assert_select ".activity-table tbody th", /Sin marca de tiempo/
    assert_select ".translation_missing", count: 0
  end

  private

  def daily(id, date, hits: 100, source: "river", catalog: "a" * 32, engine: "smf20")
    fields = { "date" => date, "hits" => hits, "topics" => 3, "posts" => 4, "registers" => 5, "most_on" => 6 }
    ImportedActivityRecord.import!({ "type" => "activity_record", "catalog" => catalog,
      "engine" => engine, "kind" => "daily", "id" => id, "fields" => fields }, source: source)
  end

  def totals(id, dateline, posts: 30)
    fields = { "dateline" => dateline, "numusers" => 10, "numthreads" => 20, "numposts" => posts }
    ImportedActivityRecord.import!({ "type" => "activity_record", "catalog" => "b" * 32,
      "engine" => "mybb18", "kind" => "totals", "id" => id, "fields" => fields }, source: "river")
  end
end
