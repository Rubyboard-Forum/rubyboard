require "test_helper"

class ImportedHistoriesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "ArchiveWriter")
    @forum = Category.create!(name: "Club").forums.create!(name: "Fishing")
    ImportReference.create!(source: "river", kind: "forum", original_id: 7, local_id: @forum.id)
    @path = admin_imported_histories_path("river")
  end

  test "only an owner may inspect history, including in a moderated forum" do
    record(81)
    get @path
    assert_redirected_to new_session_path
    sign_in @writer
    get @path
    assert_response :forbidden

    team = Group.create!(name: "Review team")
    team.members << @writer
    @forum.forum_grants.create!(audience: "group", group: team, can_view: true, can_read: true, can_moderate: true)
    get @path
    assert_response :forbidden
    assert_not_includes response.body, "report_events"
    get admin_import_audit_path("river")
    assert_response :forbidden
  end

  test "the access audit and index include only available records from that import" do
    freeze_time do
      current = record(81521, occurred_at: 4.days.ago)
      record(81522, expires_at: 1.second.ago)
      record(81523, expires_at: Time.current)
      record(81524, kind: "evidence", expires_at: 1.hour.from_now, occurred_at: nil)
      record(81525, source: "ocean")
      sign_in @owner
      get admin_import_audit_path("river")
      assert_response :success
      assert_select "a[href=?]", @path, text: "Imported history (2)"

      statements = []
      listener = lambda do |*args|
        sql = args.last[:sql]
        statements << sql if sql.match?(/\ASELECT .* FROM "imported_histories"/i)
      end
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { get @path }
      assert_response :success
      assert_includes response.headers["Cache-Control"], "no-store"
      assert statements.any?
      assert_no_match(/"imported_histories"\.(\*|"payload"|"actor_id"|"member_id")/, statements.join)
      assert_select "a[href=?]", admin_import_audit_path("river")
      assert_select "a[href=?][aria-current=page]", @path, text: "All (2)"
      assert_select "article", count: 2
      assert_select "article strong", "Report note · Record ##{current.id}"
      assert_select "article time", text: I18n.l(current.occurred_at, format: :board)
      assert_select "article", /Date unknown/
      assert_select "article p", /rubyboard.*report_events #81521/
      assert_select "article p", /#81524/
      assert_select "code", "bin/forum-move review-history"
      assert_select "code", "docs/imports/protected-history.md"
      assert_no_match(/#8152[235]|secret words|ArchiveWriter|example\.test/, response.body)

      travel 1.hour
      get @path
      assert_select "article", count: 1
      assert_select "a[href=?]", @path, text: "All (1)"
    end
  end

  test "only currently readable local posts linked to this import get links" do
    first = @forum.start_topic(@writer, "Hidden title", "First secret body").posts.sole
    other = first.topic.posts.create!(member: @writer, body: "Second secret body")
    ImportReference.create!(source: "river", kind: "post", original_id: 10, local_id: first.id)
    ImportReference.create!(source: "ocean", kind: "post", original_id: 10, local_id: other.id)
    record(1, post_id: first.id)
    record(2, post_id: other.id)
    sign_in @owner
    get @path
    assert_select "article a", count: 1
    assert_select "article a[href=?]", post_path(first), text: "Post ##{first.id}"
    assert_no_match(/Hidden title|secret body/, response.body)
    first.update_columns(removed_at: Time.current)
    get @path
    assert_select "article", count: 2
    assert_select "article a", count: 0
  end

  test "kind filters retain stable paging, totals and the selected kind" do
    date = 3.days.ago
    31.times { |i| record(1000 + i, occurred_at: date) }
    record(5000, kind: "moderation")
    sign_in @owner
    get @path, params: { kind: "report_note" }
    assert_response :success
    assert_select "article", count: 30
    assert_select "article:first-of-type p", /#1030/
    assert_select "a[href=?]", @path, text: "All (32)"
    assert_select "a[aria-current=page]", text: "Report note (31)"
    assert_select "a", text: "Moderation (1)"
    assert_select ".page-jump input[name=kind][value=report_note]"
    next_page = admin_imported_histories_path("river", kind: "report_note", page: 2)
    assert_select ".pages a[rel=next][href=?]", next_page
    get next_page
    assert_select "article", count: 1
    assert_select "article p", /#1000/
  end

  test "unknown sources or invalid filters fail closed and a valid empty view is clear" do
    record(123, source: "ocean")
    sign_in @owner
    get admin_imported_histories_path("ocean")
    assert_response :not_found
    get @path, params: { kind: "secret words" }
    assert_response :not_found
    assert_not_includes response.body, "secret words"
    get @path
    assert_response :success
    assert_select "p", "No records in this view."
    assert_select "article", count: 0
  end

  private

  def record(id, **attrs)
    ImportedHistory.create!({
      source: "river", origin: "a" * 32, engine: "rubyboard", kind: "report_note",
      original_table: "report_events", original_id: id, occurred_at: 2.days.ago,
      member_id: @writer.id, actor_id: @owner.id, forum_id: @forum.id,
      payload: { data: { staff_note: "secret words", email: @writer.email } }.to_json
    }.merge(attrs))
  end
end
