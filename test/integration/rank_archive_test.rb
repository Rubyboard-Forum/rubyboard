require "test_helper"

class RankArchiveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @automatic = { "id" => 700, "label" => "Regular", "minimum" => 20, "stars" => 3, "image" => "{theme}/star.png" }
    @special = { "id" => 701, "label" => "Weekender", "minimum" => nil, "stars" => 0, "image" => "" }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "only an owner review turns imported names into live ranks, and an owner's subsequent changes win" do
    source = write_source
    trial = BoardMove::Import.new(source, source: "club")
    assert_no_difference %w[Rank.count ImportedRank.count ImportedRankHolder.count Member.count] do
      trial.run
    end
    BoardMove::StagedImport.new(source, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_equal 2, MoveReceipt.sole.retained("rank")
    assert_equal 1, MoveReceipt.sole.retained("rank_holder")
    assert_equal 1, MoveReceipt.sole.review[:partial_mapping]["usertitles"]
    assert_empty Rank.all
    member = Member.sole
    assert_nil member.rank
    assert_equal "Weekender", profile(member).fetch("imported_title")
    assert_equal 1, ImportedRankHolder.where(member: member).count
    pending = export("held")
    verify_round_trip(source, pending)

    ImportedRank.find_each { |entry| entry.adopt!(revision: entry.revision) }
    assert_equal 0, ImportedRankHolder.count
    assert_equal "Weekender", member.reload.rank.name
    assert_equal "Weekender", profile(member).fetch("rank")
    refute profile(member).key?("imported_title")
    refute member.staff?
    assert member.suspended?
    refute member.login_allowed?
    assert_empty member.memberships
    assert_equal 20, Rank.automatic.sole.minimum_posts
    verify_round_trip(source, export("active"))

    Rank.automatic.sole.update!(name: "Club regular", minimum_posts: 15)
    Rank.special.sole.destroy!
    edited = export("edited")
    current = []
    BoardMove::Package.new(edited).each { |row| current << row if row["type"].start_with?("rank") }
    assert_equal 1, current.size
    assert_equal ["Club regular", 15, 3, "{theme}/star.png"], current.first.values_at("label", "minimum", "stars", "image")
    assert_nil member.reload.rank
  end

  test "local titles and ladders travel through a private RubyBoard package too" do
    local = create_member
    local.update!(rank: Rank.create!(name: "Preservationist"))
    Rank.create!(name: "Camera club", minimum_posts: 10)
    Category.create!(name: "Club").forums.create!(name: "Cameras").start_topic(local, "Hi", "Hello")
    path = export("local")
    result = []
    BoardMove::Package.new(path).each { |row| result << row if row["type"].start_with?("rank") }
    assert_equal 3, result.size
    assert_equal [local.id, local.rank_id], result.last.values_at("member", "rank")
    assert_equal ["Preservationist", nil], result.first.values_at("label", "minimum")
    assert_equal ["Camera club", 10], result.second.values_at("label", "minimum")
  end

  test "closing an account clears its pending title and does not restore an assignment on export" do
    path = write_source
    trial = BoardMove::Import.new(path, source: "club")
    trial.run
    BoardMove::Import.new(path, source: "club").run(apply: trial.approval)
    owner = create_member(role: "owner", name: "Host")
    password = "correct horse battery staple"
    code = ArchiveIdentity.sole.issue!(owner, password)
    member = ArchiveIdentity.claim!(code, password, password)
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_empty ImportedRankHolder.all
    assert_equal 0, BoardMove::Inventory.report(export("closed")).fetch(:packaged)["rank_holder"]
  end

  test "invalid references, repeated holders and malformed image paths never enter the board" do
    [@special.merge("label" => "<em>New</em>"), @automatic.merge("image" => "../private.png"),
      @automatic.merge("image" => "https://example.test/a.gif"), @automatic.merge("minimum" => -1),
      @special.except("minimum"), @automatic.merge("stars" => 256)].each do |row|
      assert_raises(BoardMove::Invalid) { BoardMove::RankRecord.validate!(row) }
    end
    [700, 999, 701].each do |rank|
      path = write_source(name: "bad#{rank}", extra: rank)
      assert_no_difference %w[Member.count ImportedRank.count ImportedRankHolder.count] do
        assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "bad").run }
      end
    end
  end

  test "original image references never replace a newer native rank" do
    issues = []
    entries = [{ "origin" => "x", "id" => 700, "data" => {
      "baseline" => JSON.generate(@automatic.merge("image" => "")), "source" => JSON.generate(@automatic) } }]
    history = Struct.new(:rank_records).new(entries)
    archive = BoardMove::NativeRankHistory.new(nil, "phpbb33", history, ->(*args) { issues << args })
    current = BoardMove::RankRecord::Catalog.new
    current.add(@automatic.merge("image" => "", "minimum" => 30))
    archive.restore(current, Set.new)
    assert_equal 1, issues.size
    assert_equal [30, ""], current.definitions[700].values_at("minimum", "image")
    same = BoardMove::RankRecord::Catalog.new
    same.add(@automatic.merge("image" => ""))
    archive.restore(same, Set.new)
    assert_equal @automatic, same.definitions[700]
  end

  private

  def profile(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(file.read) { |zip| return JSON.parse(zip.read("profile.json")) }
  ensure
    file&.close
  end

  def verify_round_trip(source, destination)
    results = BoardMove::ContentComparison.compare(source, destination).fetch(:comparisons)
    assert_equal({ matched: 2, missing: 0, added: 0 }, results.fetch("rank"))
    assert_equal({ matched: 1, missing: 0, added: 0 }, results.fetch("rank_holder"))
  end

  def folder(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def export(name)
    destination = folder(name)
    BoardMove::Export.run(destination)
    destination
  end

  def write_source(name: "incoming", extra: nil)
    path = folder(name)
    stamp = Time.utc(2025, 6, 1, 23, 55).to_i
    BoardMove::Package.new(path).write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "mybb18")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 17, name: "Marta", time: stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: "active")
      out.add("table", table: "usertitles", rows: 1)
      out.add("rank", **@automatic)
      out.add("rank", **@special)
      out.add("rank_holder", member: 17, rank: extra) if extra
      out.add("rank_holder", member: 17, rank: 701)
    end
    path
  end
end
