require "test_helper"

class SavedSearchMoveTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @time = 3.days.ago.to_i
    @base = { member: 2, forum: 11, name: "Private film search", filters: {
      "q" => "film café", "author" => "aUtHoR", "from" => 10.days.ago.to_date.iso8601, "to" => Date.tomorrow.iso8601
    }, author_id: 1 }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "saving a grouped search keeps the view on the board and in a private move" do
    member = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Lenses")
    topic = forum.start_topic(member, "Lenses", "My telephoto lens")
    reply = topic.posts.create!(member: member, body: "Which telephoto?")
    sign_in(member)
    get search_path(q: "telephoto", view: "topics")
    assert_select "input[name='saved_search[view]'][value=topics]"
    post saved_searches_path, params: { saved_search: { q: "telephoto", name: "Long lenses", view: "topics" } }
    follow_redirect!
    assert_select "input[name=view][value=topics][checked]"
    assert_select ".row", 1
    assert_select ".row a[href=?]", post_path(reply)
    path = directory("scoped")
    BoardMove::Export.run(path)
    assert_equal({ "q" => "telephoto", "view" => "topics" }, search_rows(path).sole.fetch("filters"))
  end

  test "private export preserves original criteria including revoked forum scopes and binds only attributed authors" do
    reader = create_member(name: "Reader")
    author = create_member(name: "Author")
    closed = create_member(name: "Former")
    hidden = Member.create!(name: "Dormant", suspended_at: Time.current)
    ArchiveIdentity.create!(member: hidden, status: "active")
    ImportReference.create!(source: "old", kind: "author", original_id: 8, local_id: hidden.id, original_name: "Original hidden name")
    guest = Member.create!(name: "GuestArchive", suspended_at: Time.current)
    ArchiveIdentity.create!(member: guest, status: "guest")
    ImportReference.create!(source: "old", kind: "author", original_id: -9, local_id: guest.id, original_name: "Original guest name")
    board = Category.create!(name: "Club")
    forum = board.forums.create!(name: "Private room", access_mode: "public")
    public_forum = board.forums.create!(name: "Gallery", access_mode: "public")
    public_forum.start_topic(author, "Existing topic", "Ordinary published writing")
    scoped = save(reader, "Scoped search", q: "Unpublished keywords", author: "aUtHoR", forum_id: forum.id.to_s)
    forum_only = save(reader, "Forum only", forum_id: public_forum.id.to_s)
    former = save(reader, "Former author's posts", author: "Former")
    unknown = save(reader, "Old author's handle", author: hidden.name)
    guest_filter = save(reader, "Guest handle", author: guest.name)
    AccountClosure.reapply!(closed, confirmation: closed.name)
    forum.update!(access_mode: "staff")
    assert_not SavedSearch.available_to(reader).exists?(scoped.id)
    path = directory("source")
    without_search do
      assert_equal 5, BoardMove::Export.run(path).fetch("saved_search")
    end
    rows = search_rows(path).index_by { |row| row.fetch("name") }
    assert_equal JSON.parse(scoped.criteria), rows.fetch(scoped.name)["filters"]
    assert_equal reader.id, rows.fetch(scoped.name)["member"]
    assert_equal forum.id, rows.fetch(scoped.name)["forum"]
    assert_equal author.id, rows.fetch(scoped.name)["author_id"]
    assert_equal({}, rows.fetch(forum_only.name)["filters"])
    assert_equal public_forum.id, rows.fetch(forum_only.name)["forum"]
    assert_equal closed.id, rows.fetch(former.name)["author_id"]
    [unknown, guest_filter].each do |search|
      assert_equal JSON.parse(search.criteria), rows.fetch(search.name)["filters"]
      assert_not rows.fetch(search.name).key?("author_id")
    end
    assert_not_includes BoardMove::Package.new(path).discussions.read, "Unpublished keywords"
    assert_not_includes BoardMove::Package.new(path).discussions.read, scoped.name
    assert_not_includes scoped.criteria_before_type_cast, "Unpublished keywords"
    assert_not_includes scoped.name_before_type_cast, scoped.name
  end

  test "import remaps a colliding author and a scoped forum without searching, leaking or granting access" do
    host = create_member(name: "Host", role: "owner")
    colliding_author = create_member(name: "Author")
    colliding_reader = create_member(name: "Reader")
    public_forum = Category.create!(name: "Existing").forums.create!(name: "Public", access_mode: "public")
    public_forum.start_topic(colliding_author, "Unrelated film", "film café")
    package = write_package("incoming", [@base, { member: 2, forum: 0, name: "All forums", filters: { "q" => "Unpublished secret" } },
      { member: 2, forum: 12, name: "Only this forum", filters: {} }])
    trial = BoardMove::Import.new(package, source: "club")
    without_search do
      assert_no_difference %w[SavedSearch.count Member.count MoveReceipt.count Alert.count ReadMark.count] do
        trial.run
      end
      assert_difference "SavedSearch.count", 3 do
        assert_no_difference %w[Alert.count ReadMark.count] do
          BoardMove::StagedImport.new(package, source: "club").resume!(apply: trial.approval, batch_size: 1)
        end
      end
    end
    assert_equal 3, MoveReceipt.sole.retained("saved_search")
    reader = Member.find(mapped("club", "author", 2))
    author = Member.find(mapped("club", "author", 1))
    forum = Forum.find(mapped("club", "forum", 11))
    searches = SavedSearch.where(member: reader).to_a.index_by(&:name)
    search = searches.fetch(@base[:name])
    refute_equal colliding_reader.id, search.member_id
    refute_equal colliding_author.name, author.name
    assert_equal forum.id, search.forum_id
    assert_nil searches.fetch("All forums").forum_id
    assert_equal mapped("club", "forum", 12), searches.fetch("Only this forum").forum_id
    assert_empty SavedSearch.available_to(reader)
    assert_empty SavedSearch.where(member: colliding_reader)
    assert_equal author.name, search.filters[:author]
    assert_equal author.id, JSON.parse(search.criteria)["author_id"]
    assert_not search.filters.key?(:author_id)
    assert_not_includes search.criteria_before_type_cast, "film café"
    assert_not_includes search.name_before_type_cast, @base[:name]

    # A verified binding must survive another private export even before the
    # archived author is eligible for sign-in or attributed-name searches.
    refute Member.attributed.exists?(author.id)
    outgoing = directory("outgoing")
    assert_equal 3, BoardMove::Export.run(outgoing).fetch("saved_search")
    returned = search_rows(outgoing).find { |row| row["name"] == @base[:name] }
    assert_equal author.id, returned["author_id"]
    assert_equal author.name, returned.dig("filters", "author")
    assert_equal forum.id, returned["forum"]
    assert_equal @base[:filters].except("author"), returned["filters"].except("author")

    [reader, author].each do |member|
      identity = ArchiveIdentity.find_by!(member: member)
      ArchiveIdentity.claim!(identity.issue!(host, PASSWORD), PASSWORD, PASSWORD)
    end
    reader.reload
    author.reload.update!(name: "ClaimedAuthor")
    assert_equal "ClaimedAuthor", search.filters[:author]
    assert_equal author.id, JSON.parse(search.criteria)["author_id"]
    post session_path, params: { email: reader.name, password: PASSWORD }
    assert_response :see_other
    get saved_searches_path
    assert_response :success
    assert_includes response.body, "Search unavailable"
    assert_not_includes response.body, search.name
    get saved_search_path(search)
    assert_response :not_found
    forum.update!(access_mode: "public")
    get saved_search_path(search)
    assert_response :success
    assert_select "input[name=author][value=ClaimedAuthor]"
    assert_includes response.body, "Imported film topic"
    assert_not_includes response.body, "Unrelated film"
    staff = open_session
    staff.sign_in(host)
    staff.get saved_searches_path(member_id: reader.id)
    staff.assert_select ".saved-search", count: 0
    staff.get saved_search_path(search)
    staff.assert_response :not_found
    staff.delete saved_search_path(search)
    staff.assert_response :not_found
    assert SavedSearch.exists?(search.id)
    AccountClosure.reapply!(reader, confirmation: reader.name)
    assert_empty SavedSearch.where(member: reader)
  end

  test "invalid filter shapes, references, duplicate names and excessive lists roll back the move" do
    invalid = [@base.merge(member: 99), @base.merge(member: 3), @base.merge(forum: 99), @base.merge(forum: "11"),
      @base.merge(forum: -1), @base.merge(name: ""), @base.merge(name: "\u00a0"), @base.merge(name: "trim me "),
      @base.merge(name: "x" * 49), @base.merge(filters: []), @base.merge(filters: { "forum_id" => "11" }),
      @base.except(:author_id).merge(forum: 0, filters: { "view" => "topics" }),
      @base.merge(filters: { "author" => "Author", "view" => "other" }),
      @base.merge(filters: { "author" => "Author", "page" => "1" }), @base.merge(filters: { "author" => ["Author"] }),
      @base.merge(filters: { "author" => "x" * 25 }), @base.merge(filters: { "q" => "x" * 101 }),
      @base.merge(filters: { "author" => "Author", "q" => "a\0b" }), @base.merge(filters: { "author" => "Author", "from" => "2024-02-30" }),
      @base.merge(filters: { "author" => "Author", "from" => "2024-02-20", "to" => "2024-02-10" }),
      @base.merge(author_id: 99), @base.merge(author_id: 3), @base.merge(author_id: "1"), @base.merge(author_id: nil),
      @base.merge(filters: { "q" => "no bound author" }), @base.except(:author_id).merge(forum: 0, filters: {}),
      @base.merge(executable: "DROP TABLE posts")]
    invalid.each_with_index do |record, index|
      path = write_package("invalid#{index}", [@base, record.merge(name: record[:name] == @base[:name] ? "Second search" : record[:name])])
      assert_no_difference %w[Member.count Forum.count SavedSearch.count ImportReference.count MoveReceipt.count] do
        assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "invalid").run }
      end
    end
    duplicate = write_package("duplicate", [@base, @base.merge(name: @base[:name].upcase)])
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(duplicate, source: "invalid").run }
    excessive = write_package("excessive", Array.new(SavedSearch::LIMIT + 1) { |i| @base.merge(name: "Search #{i}") })
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(excessive, source: "invalid").run }
    assert_empty SavedSearch.all
    assert_empty Member.all
    assert_empty MoveReceipt.all
  end

  test "bound author display never looks up an unclaimed account's new private handle or searches a reused one" do
    reader = create_member(name: "Reader")
    host = create_member(name: "Host", role: "owner")
    author = Member.create!(name: "OldAlias", suspended_at: Time.current)
    identity = ArchiveIdentity.create!(member: author, status: "active")
    ImportReference.create!(source: "club", kind: "author", original_id: 1, local_id: author.id, original_name: "Earlier author")
    search = SavedSearch.create!(member: reader, name: "Bound author", criteria: JSON.generate("author" => "OldAlias", "author_id" => author.id))
    assert_equal({ author: "OldAlias" }, search.filters)
    author.update!(name: "PrivateNewAlias")
    unrelated = create_member(name: "OldAlias")
    forum = Category.create!(name: "Club").forums.create!(name: "Gallery", access_mode: "public")
    forum.start_topic(unrelated, "Unrelated reused name", "Writing")
    assert_equal({ author: "[OldAlias]" }, search.filters)
    assert_empty PostSearch.new(reader, search.filters).posts
    assert_equal({ "author" => "OldAlias", "author_id" => author.id }, JSON.parse(search.criteria))
    ArchiveIdentity.claim!(identity.issue!(host, PASSWORD), PASSWORD, PASSWORD)
    assert_equal({ author: "PrivateNewAlias" }, search.filters)
    AccountClosure.reapply!(author.reload, confirmation: author.name)
    # Closed authors retain public attribution, not an address or profile.
    assert_equal({ author: "PrivateNewAlias" }, search.filters)
    assert SavedSearch.exists?(search.id)
  end

  test "standalone record rejects non-string keys and bad encodings while allowing literal search terms" do
    row = @base.transform_keys(&:to_s).merge("type" => "saved_search")
    assert_equal row, BoardMove::SearchRecord.validate!(row)
    assert_raises(BoardMove::Invalid) { BoardMove::SearchRecord.validate!(row.merge(:extra => "invalid")) }
    assert_raises(BoardMove::Invalid) { BoardMove::SearchRecord.validate!(row.merge("filters" => { q: "invalid" })) }
    assert_raises(BoardMove::Invalid) { BoardMove::SearchRecord.validate!(row.merge("name" => "\xff".b)) }
    literal = row.merge("filters" => { "author" => "Author", "q" => "\"OR\" & film\nroll" })
    assert_equal literal, BoardMove::SearchRecord.validate!(literal)
  end

  private

  def without_search
    calls = 0
    trace = TracePoint.new(:call) { calls += 1 }
    trace.enable(target: PostSearch.instance_method(:initialize)) { yield }
    assert_equal 0, calls, "Moving a saved search must not execute it"
  end

  def save(owner, name, filters)
    SavedSearch.store!(owner, name, PostSearch.new(owner, filters))
  end

  def directory(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def mapped(source, kind, id)
    ImportReference.find_by!(source: source, kind: kind, original_id: id).local_id
  end

  def search_rows(path)
    rows = []
    BoardMove::Package.new(path).each { |row| rows << row if row["type"] == "saved_search" }
    rows
  end

  def write_package(name, rows)
    path = directory(name)
    BoardMove::Package.new(path).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "rubyboard")
        records.add("forum", id: 11, name: "Gallery")
        records.add("topic", id: 31, title: "Imported film topic", pinned: false, locked: false)
        records.add("post", id: 41, author: 1, name: "Author", time: @time, body: "A film café")
        records.add("forum", id: 12, name: "Workshop")
        records.add("topic", id: 32, title: "Imported workshop", pinned: false, locked: false)
        records.add("post", id: 42, author: 1, name: "Author", time: @time, body: "Ordinary discussion")
        records.finish
      end
      out.add("section", id: 10, name: "Club", position: 1)
      [11, 12].each { |id| out.add("branch", id: id, section: 10, parent: 0, position: id, description: "", access: "staff") }
      %w[Author Reader Guest].each_with_index do |member, index|
        out.add("member", id: index + 1, name: member, time: @time, signature: "", status: index == 2 ? "guest" : "active")
      end
      rows.each { |record| out.add("saved_search", **record) }
    end
    path
  end
end
