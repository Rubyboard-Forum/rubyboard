require "test_helper"
require_relative "../ops/access_comparison_fixture"

class ImportAccessComparisonTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("access-comparison-")).realpath
    @directory = @root.join("input").tap { |path| path.mkdir(0o700) }
    @owner = create_member(name: "Host", role: "owner")
    @reader = AccessComparisonFixture.load(@directory, owner: @owner, password: "correct horse battery staple")
    @path = admin_import_access_comparison_path("lake")
  end

  teardown { FileUtils.remove_entry_secure(@root) }

  test "only an owner may inspect earlier permissions and the comparison changes no grants" do
    get @path
    assert_redirected_to new_session_path
    post session_path, params: { email: @reader.name, password: "correct horse battery staple" }
    get @path
    assert_response :forbidden
    delete session_path
    sign_in @owner
    get admin_import_audit_path("lake")
    assert_select "a[href=?]", @path, "Compare with MyBB 1.8"
    assert_select "#import-summary", /Wider 1 · Narrower 1 · Unknown 1/
    assert_select "#import-summary", /Forums 3 · Topics 3 · Posts 3/
    assert_select "#import-summary", /Member records 2/
    assert_select "#import-summary a[href=?]", admin_import_access_comparison_path("lake", filter: "review")
    assert_no_changes -> { [Forum.pluck(:access_mode), ForumGrant.count, Membership.count] } do
      get @path
      assert_response :success
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_select "#comparison-21 tr.change-wider", count: 2
      assert_select "#comparison-22 tr.change-reduced", count: 2
      assert_select "#comparison-23 tr.change-unknown", minimum: 1
      assert_select "#comparison-23", /password protected/
      get @path, params: { reader: "#11" }
      assert_response :success
      assert_select "#comparison-21 tr.change-wider", count: 5
      assert_select "#comparison-22 tr.change-reduced", count: 5
      assert_no_match(/Private group detail|@example|translation missing/i, response.body)
      get @path, params: { reader: @reader.name.downcase, filter: "wider" }
      assert_response :success
      assert_select "table.permission-diff", count: 1
      assert_select "#comparison-21 tr.change-wider", count: 5
    end
  end

  test "dormant accounts, missing references and a foreign reader cannot be treated as guests" do
    sign_in @owner
    get @path, params: { reader: "#12" }
    assert_response :success
    assert_select "p[role=status]", /cannot sign in/
    assert_select "tr.change-held", minimum: 5
    assert_select "tr.change-wider", count: 0
    [@owner.name, "#7", "bad name"].each do |reader|
      get @path, params: { reader: reader }
      assert_response :unprocessable_content
      assert_select ".permission-diff", count: 0
    end
    [{ filter: "other" }, { reader: ["Chris"] }, { page: "-1" }, { apply: "yes" }].each do |query|
      get @path, params: query
      assert_response :bad_request
    end
    ImportedAccessRecord.where(source: "lake").first.destroy!
    get @path
    assert_response :unprocessable_content
    assert_select "[role=alert]", /incomplete/
    get admin_import_audit_path("lake")
    assert_response :success
    assert_select "#import-summary", /Earlier guest access is unknown/
    assert_select "#import-summary", text: /Wider 0/, count: 0
  end

  test "anonymous posts have their own negative author reference outside the account inventory" do
    anonymous = create_member(name: "Unknown")
    ImportReference.create!(source: "lake", kind: "author", original_id: -91, local_id: anonymous.id, original_name: "Guest")
    compare = ImportedAccessComparison.new("lake")
    assert_equal 11, compare.reader("#11").original_id
    assert_raises(ImportedAccessComparison::UnknownReader) { compare.reader("Unknown") }
  end

  test "offline report reconciles every mapped reader with the original package and writes no names" do
    path = @root.join("report.jsonl")
    args = { source: "lake", file: path, package: @directory }
    counts = ImportedAccessReport.write(**args)
    assert_equal 3, counts[:readers]
    assert_equal 1, counts[:disabled]
    assert_equal 9, counts[:pairs]
    assert_equal 2, counts[:wider]
    assert_equal 1, counts[:members_with_wider_access]
    assert_equal 1, counts[:wider_guest_forums]
    assert_operator counts[:uncertain_readers], :>=, 1
    assert_equal 0o600, path.stat.mode & 0o777
    refute_match(/Chris|Alex|Private group detail|Club records/, path.read)
    rows = path.readlines.map { |line| JSON.parse(line) }
    assert_equal 9, rows.size
    assert_equal [nil, 11], rows.select { |r| r.dig("differences", "read") == "wider" }.map { |r| r["original_member"] }
    assert_raises(Errno::EEXIST) { ImportedAccessReport.write(**args) }
    wrong = @root.join("wrong.jsonl")
    MoveReceipt.where(source: "lake").update_all(checksum: "a" * 64)
    assert_raises(ImportedAccessComparison::Incomplete) { ImportedAccessReport.write(**args.merge(file: wrong)) }
    refute wrong.exist?
  end
end
