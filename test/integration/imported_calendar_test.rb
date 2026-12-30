require "test_helper"

class ImportedCalendarTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    ImportReference.create!(source: "river", kind: "forum", original_id: 1, local_id: @forum.id)
    @path = admin_imported_calendar_path("river")
  end

  test "only owners can follow an access review into the private calendar" do
    holiday(1, "0004-01-01", "New year")
    get @path
    assert_redirected_to new_session_path
    reader = create_member
    team = Group.create!(name: "Stewards")
    team.members << reader
    @forum.forum_grants.create!(group: team, audience: "group", can_view: true, can_read: true, can_moderate: true)
    sign_in reader
    get @path
    assert_response :forbidden
    refute_includes response.body, "New year"
    get admin_import_audit_path("river")
    assert_response :forbidden
  end

  test "the audit link only appears for a source with calendar records" do
    sign_in @owner
    get admin_import_audit_path("river")
    assert_select "a[href=?]", @path, count: 0
    get @path
    assert_response :not_found
    holiday(1, "0004-01-01", "New year")
    get admin_import_audit_path("river")
    assert_select "a[href=?]", @path, text: "Imported calendar"
    get @path
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".acp-menu a[aria-current=page][href=?]", admin_transfer_path
    assert_select ".acp-main a[href=?]", admin_import_audit_path("river")
    assert_select ".acp-main form:not([method=get])", count: 0
    assert_select ".calendar-counts dd", text: "Unknown"
    assert_select ".calendar-holiday", /Every January 1/
    assert_select ".translation_missing", count: 0
  end

  test "a leap day recurs only for the sentinel of the selected SMF version" do
    %w[smf20 smf21].each_with_index do |engine, index|
      catalog = index.zero? ? "a" * 32 : "b" * 32
      %w[0004-02-29 1004-02-29 2024-02-29 2025-02-29 0000-00-00].each_with_index do |date, i|
        holiday(i + 1, date, "February", engine: engine, catalog: catalog)
      end
    end
    sign_in @owner
    %w[a b].each_with_index do |letter, index|
      get @path, params: { catalog: letter * 32 }
      assert_response :success
      assert_select ".calendar-snapshots a", count: 2
      assert_select ".calendar-snapshots a[aria-current=page]", /SMF 2\.#{index}/
      assert_select ".calendar-holiday", count: 5
      assert_select ".calendar-holiday strong", text: "February", count: 5
      assert_select ".calendar-holiday", text: /Invalid date/, count: 2
      assert_select ".calendar-holiday", text: /Fixed date/, count: 2
      annual = css_select(".calendar-holiday").select { |row| row.text.include?("Every February 29") }.sole
      assert_equal index.zero? ? "0004-02-29" : "1004-02-29", annual.at_css("code").text
    end
  end

  test "source and catalog stay scoped through pagination with escaped holiday titles" do
    24.times { |i| holiday(i + 1, "0004-02-29", "Repeated") }
    holiday(25, "2024-04-04", "")
    holiday(26, "2025-01-01", "<b>A & B</b>")
    holiday(1, "2025-01-01", "Other snapshot", catalog: "b" * 32)
    holiday(1, "2025-01-01", "Other board", source: "lake", catalog: "c" * 32)
    sign_in @owner
    get @path
    assert_select ".calendar-holiday", count: 25
    assert_select ".calendar-holiday strong", "Untitled holiday"
    refute_match(/Other board|Other snapshot|A &amp; B/, response.body)
    last = admin_imported_calendar_path("river", catalog: "a" * 32, page: 2)
    assert_select ".pages a[rel=next][href=?]", last
    assert_select ".page-jump input[name=catalog][value=?]", "a" * 32
    get last
    assert_response :success
    assert_select ".calendar-holiday", count: 1
    assert_select ".calendar-holiday strong", "<b>A & B</b>"
    assert_select ".calendar-holiday b", count: 0
    refute_match(/Other board|Other snapshot|Repeated/, response.body)
    ["c" * 32, ["a" * 32], "absent"].each do |unknown|
      get @path, params: { catalog: unknown }
      assert_response :not_found
      refute_match(/Repeated|Other board/, response.body)
    end
  end

  test "Spanish owners can distinguish the exact original date from annual observance" do
    @owner.update!(locale: "es-ES")
    holiday(1, "1004-02-29", "Fiesta", engine: "smf21")
    holiday(2, "2024-12-01", "Fiesta", engine: "smf21")
    sign_in @owner
    get @path
    assert_response :success
    assert_select "h1", "Calendario importado"
    assert_select ".calendar-key", /1004/
    assert_select ".calendar-holiday code", "1004-02-29"
    assert_select ".calendar-holiday", /Cada 29 de febrero/
    assert_select ".calendar-holiday", /Fecha fija/
    assert_select ".translation_missing", count: 0
  end

  test "SMF settings use the enable flag only and event evidence never loads into a page" do
    add = ->(kind, id, fields) do
      ImportedCalendarRecord.import!({ "type" => "calendar_record", "engine" => "smf21", "catalog" => "d" * 32,
        "kind" => kind, "id" => id, "fields" => fields }, source: "river")
    end
    add.call("event", 51487, "start_date" => "2034-04-04", "end_date" => "2034-04-06", "id_member" => 167003,
      "id_board" => 21103, "id_topic" => 455622, "title" => "Unpublished concert", "location" => "Private hall",
      "start_time" => nil, "end_time" => nil, "timezone" => "Hidden timezone")
    add.call("policy", 1, "id_group" => -1, "permission" => "calendar_view", "add_deny" => 1)
    sign_in @owner
    assert_calendar_rows_loaded(0) { get @path, params: { kind: "event", id: 51487 } }
    assert_response :success
    assert_select ".calendar-counts div", /Events\s*1/
    assert_select ".calendar-counts div", /Permission records\s*1/
    assert_select ".calendar-counts dd", text: "Unknown"
    refute_match(/Unpublished concert|Private hall|Hidden timezone|2034-04-04|167003|21103|455622|51487|calendar_view/, response.body)

    add.call("setting", 1, "variable" => "cal_showevents", "value" => "1")
    add.call("setting", 2, "variable" => "cal_enabled", "value" => "0")
    assert_calendar_rows_loaded(2) { get @path }
    assert_select ".calendar-counts dd", text: "Disabled"
    assert_select ".calendar-counts div", /Settings\s*2/
    refute_match(/cal_showevents|cal_enabled|Unpublished concert|Private hall|Hidden timezone/, response.body)
    add.call("setting", 3, "variable" => "cal_enabled", "value" => "1")
    get @path
    assert_select ".calendar-counts dd", text: "Unknown"
  end

  test "MyBB overview counts private events, calendars and duplicate policies without loading them" do
    add = ->(kind, id, fields) do
      ImportedCalendarRecord.import!({ "type" => "calendar_record", "engine" => "mybb18", "catalog" => "a" * 32,
        "kind" => kind, "id" => id, "fields" => fields }, source: "river")
    end
    add.call("setting", 1, "name" => "enablecalendar", "value" => "1")
    add.call("calendar", 233041, "name" => "Unlisted notes", "disporder" => 0, "startofweek" => 1,
      "showbirthdays" => 1, "eventlimit" => 3, "moderation" => 1, "allowhtml" => 1, "allowmycode" => 1,
      "allowimgcode" => 1, "allowvideocode" => 1, "allowsmilies" => 1)
    2.times do |i|
      add.call("event", 65211 + i, "cid" => 233041, "uid" => 199271, "name" => "Private trip",
        "description" => "Unlisted description", "visible" => i, "private" => i, "dateline" => 1458665120,
        "starttime" => 1458965120, "endtime" => 0, "timezone" => "1", "ignoretimezone" => 0,
        "usingtime" => 1, "repeats" => "Serialized recurrence")
      add.call("policy", i + 1, "cid" => 233041, "gid" => 150077, "canviewcalendar" => 1,
        "canaddevents" => 1, "canbypasseventmod" => 1, "canmoderateevents" => 0)
    end
    sign_in @owner
    assert_calendar_rows_loaded(1) { get @path }
    assert_response :success
    assert_select "h2", /MyBB 1.8/
    assert_select ".calendar-counts dd", text: "Enabled"
    assert_select ".calendar-counts div", /Calendar records\s*1/
    assert_select ".calendar-counts div", /Events\s*2/
    assert_select ".calendar-counts div", /Permission records\s*2/
    assert_select ".calendar-holiday, .calendar-key", count: 0
    refute_match(/Unlisted|Private trip|Serialized recurrence|1458665120|199271|150077|233041|65211|65212/, response.body)
  end

  private

  def assert_calendar_rows_loaded(expected)
    loaded = 0
    count = lambda do |*args|
      data = args.last
      loaded += data[:record_count] if data[:class_name] == "ImportedCalendarRecord"
    end
    ActiveSupport::Notifications.subscribed(count, "instantiation.active_record") { yield }
    assert_equal expected, loaded
  end

  def holiday(id, date, title, source: "river", catalog: "a" * 32, engine: "smf20")
    ImportedCalendarRecord.import!({ "type" => "calendar_record", "engine" => engine, "catalog" => catalog,
      "kind" => "holiday", "id" => id, "fields" => { "event_date" => date, "title" => title } }, source: source)
  end
end
