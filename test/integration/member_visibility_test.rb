require "test_helper"

class MemberVisibilityTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("visibility-")).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
    @owner = create_member(name: "Host", role: "owner")
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "only the verified member can see the earlier choices and decide to make presence visible" do
    input = import([history("mybb18", 90, "invisible" => 0, "hideemail" => 1),
      history("phpbb32", 91, "user_allow_viewonline" => 0, "user_allow_viewemail" => 1)])
    saved = ImportedHistory.find_by!(original_id: 90)
    other = ImportedHistory.find_by!(original_id: 91)
    refute_includes input.join("records.jsonl").read, "hideemail"
    refute_includes saved.payload_before_type_cast, "invisible"
    assert_empty ImportedHistory.reviewable
    sign_in @owner
    get edit_profile_path(member_id: saved.member_id)
    assert_select "#earlier-visibility", count: 0
    get admin_imported_histories_path("lake", kind: "member_visibility")
    assert_response :not_found
    delete session_path
    identity = ArchiveIdentity.find_by!(member_id: saved.member_id)
    member = Member.find(identity.member_id)
    member.assign_attributes(password: "correct horse battery staple", suspended_at: nil, email_less_status: "active")
    assert member.login_allowed?
    assert_nil EarlierVisibility.for_member(member)
    member = claim(identity)
    refute member.show_online?
    assert_nil member.email
    login(member)
    get edit_profile_path
    assert_response :success
    assert_select "#earlier-visibility", /MyBB/
    assert_select "#earlier-visibility", /allowed online status/
    assert_select "#earlier-visibility", /email visibility setting was off/
    assert_select "#earlier-visibility a[href='#member_show_online']"
    assert_select "#member_show_online[checked]", count: 0
    assert_select "input[name=discard_earlier_visibility][checked]", count: 0
    assert_equal({ "engine" => "mybb18", "show_online" => true, "allow_email" => false }, download)
    get member_path(member)
    assert_select "#earlier-visibility", count: 0
    patch profile_path, params: { member: { show_online: "1" }, discard_earlier_visibility: other.id }
    assert_response :see_other
    assert member.reload.show_online?
    assert_equal 2, ImportedHistory.count
    destination = @root.join("returned").tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(destination)
    assert BoardMove::HistoryComparison.compare(input, destination)[:ok]
    file = @root.join("review")
    assert_equal({ "member_visibility" => 2 }, BoardMove::HistoryReview.write(destination, file))
    row = file.readlines.map { |line| JSON.parse(line) }.find { |record| record["id"] == 90 }
    assert_equal saved.fields, row["data"]
    assert_equal member.id, row["member"]
    assert_equal({ "member" => 90 }, row["original"])
    patch profile_path, params: { member: { name: "!" }, discard_earlier_visibility: saved.id }
    assert_response :unprocessable_content
    assert_equal 2, ImportedHistory.count
    patch profile_path, params: { member: { signature: "Hello" }, discard_earlier_visibility: saved.id }
    assert_response :see_other
    assert_equal other.id, ImportedHistory.sole.id
    assert_nil download
    assert member.reload.show_online?
    delete session_path
    second = claim(ArchiveIdentity.find_by!(member_id: other.member_id))
    login(second)
    assert_equal({ "engine" => "phpbb32", "show_online" => false, "allow_email" => true }, download)
    refute second.show_online?
    assert_nil second.email
    AccountClosure.reapply!(second, confirmation: second.name)
    assert_empty ImportedHistory.all
  end

  test "SMF has no implied email setting and a stale claim reference cannot open the archive" do
    import([history("smf20", 90, "show_online" => 1)])
    member = claim(ArchiveIdentity.find_by!(member_id: ImportedHistory.sole.member_id))
    member.update!(locale: "es-ES")
    login(member)
    get edit_profile_path
    assert_select "#earlier-visibility", /Privacidad en tu cuenta anterior/
    refute_match(/translation_missing/, response.body)
    assert_equal({ "engine" => "smf20", "show_online" => true }, download)
    ImportReference.find_by!(kind: "claimed_author", local_id: member.id).update!(original_id: 999)
    get edit_profile_path
    assert_select "#earlier-visibility", count: 0
    assert_nil download
  end

  test "reject duplicate ownership, expired records, incomplete and non-integer switches" do
    row = history("mybb18", 91, "invisible" => 0, "hideemail" => 0)
    [{ "engine" => "phpbb33" }, { "member" => nil }, { "original" => { "member" => 90 } },
      { "expires" => 1_940_000_000 }, { "table" => "users" }, { "data" => { "hideemail" => 0 } },
      { "data" => row["data"].merge("extra" => 0) }, { "data" => row["data"].merge("hideemail" => "0") },
      { "data" => row["data"].merge("invisible" => 2) }].each do |change|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(row.merge(change)) }
    end
    assert_raises(BoardMove::Invalid) { import([row, row.merge("origin" => SecureRandom.hex(16))]) }
    assert_empty ImportedHistory.all
  end

  test "an orphaned visibility record never attaches to a coincidental local account" do
    row = history("smf21", @owner.id, "show_online" => 0)
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryImport.new("unrelated").add(row, issues: []) }
    assert_empty ImportedHistory.all
  end

  private

  def history(engine, member, fields)
    BoardMove::HistoryRecord.build({ "kind" => "member_visibility", "table" => "member_visibility",
      "id" => member, "time" => 0, "member" => member, "data" => fields }, engine: engine, origin: SecureRandom.hex(16))
  end

  def login(member)
    post session_path, params: { email: member.name, password: "correct horse battery staple" }
  end

  def download
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      return JSON.parse(zip.read("profile.json"))["earlier_visibility"]
    end
  end

  def claim(identity)
    code = identity.issue!(@owner, "correct horse battery staple")
    ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
  end

  def import(records)
    dir = @root.join("input").tap { |path| path.mkdir(0o700) }
    engine = records.first.fetch("engine")
    BoardMove::Package.new(dir).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 3, name: "Old staff forum")
        writer.add("topic", id: 4, title: "Old private title", pinned: false, locked: false)
        writer.add("post", id: 5, author: 91, name: "Chris", time: 1_500_000_100, body: "Original post")
        writer.finish
      end
      out.add("section", id: 1, name: "Earlier", position: 1)
      out.add("branch", id: 3, section: 1, parent: 0, position: 1, description: "", access: "staff")
      { 90 => "Robin", 91 => "Chris" }.each do |id, name|
        out.add("member", id: id, name: name, time: 1_500_000_000, signature: "", status: "active")
      end
      records.each { |record| out.add_history(record, preserved: true) }
    end
    trial = BoardMove::Import.new(dir, source: "lake")
    trial.run
    assert_empty ImportedHistory.all
    BoardMove::StagedImport.new(dir, source: "lake").resume!(apply: trial.approval, batch_size: 4)
    dir
  end
end
