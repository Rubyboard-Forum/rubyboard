require "test_helper"

class MoveIdentityRoundtripTest < ActiveSupport::TestCase
  setup do
    @scratch = Pathname.new(Dir.mktmpdir).realpath
  end

  teardown { FileUtils.remove_entry_secure(@scratch.to_s) }

  test "a second private move retains the original labels and the guest's related records" do
    source = package_directory("native")
    package = BoardMove::Package.new(source)
    package.write("mybb18") do |records|
      BoardTransfer.new_file(package.discussions) do |out|
        discussion = BoardTransfer::Writer.new(out, "mybb18")
        discussion.add("forum", id: 1, name: "Old discussions")
        discussion.add("topic", id: 1, title: "History", pinned: false, locked: false)
        discussion.add("post", id: 1, author: 0, name: "Guest on holiday", time: Time.current.to_i, body: "Guest post")
        discussion.add("post", id: 2, author: 5, name: "Márta López", time: Time.current.to_i, body: "Member post")
        discussion.finish
      end
      records.add("section", id: 1, name: "Club", position: 1)
      records.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "review")
      records.add("member", id: 5, name: "Márta López", time: Time.current.to_i, email: "member@example.test", earlier_name: "Older alias",
        signature: "", status: "active")
    end
    import(source, "first")
    guest = Post.find(ImportReference.find_by!(source: "first", kind: "post", original_id: 1).local_id).member
    author = Post.find(ImportReference.find_by!(source: "first", kind: "post", original_id: 2).local_id).member
    assert_match(/archive_/, guest.name)
    assert_match(/archive_/, author.name)
    assert_equal(-1, ImportReference.find_by!(source: "first", kind: "author", local_id: guest.id).original_id)

    forum = guest.posts.first.topic.forum
    group = Group.create!(name: "Historical association")
    Membership.insert!({ member_id: guest.id, group_id: group.id })
    ForumWatch.create!(member: guest, forum: forum)
    avatar = File.open(file_fixture("landscape.png"), "rb") { |file| BoardImage.process!(file, avatar: true) }
    Avatar.create!(member: guest, jpeg_data: avatar)

    roundtrip = package_directory("roundtrip")
    BoardMove::Export.run(roundtrip)
    members = {}
    BoardMove::Package.new(roundtrip).each { |row| members[row["id"]] = row if row["type"] == "member" }
    assert_equal guest.name, members.fetch(guest.id)["name"]
    assert_equal "Guest on holiday", members.fetch(guest.id)["original_name"]
    assert_equal "guest", members.fetch(guest.id)["status"]
    assert_equal author.name, members.fetch(author.id)["name"]
    assert_equal "Márta López", members.fetch(author.id)["original_name"]
    assert_equal "active", members.fetch(author.id)["status"]
    assert_equal "member@example.test", members.fetch(author.id)["email"]
    assert_equal "Older alias", members.fetch(author.id)["earlier_name"]
    bylines = BoardMove::Package.new(roundtrip).discussions.read
    assert_includes bylines, "Márta López"
    refute_includes bylines, "Older alias"
    assert_nil author.email
    refute author.login_allowed?

    import(roundtrip, "second")
    guest_reference = ImportReference.find_by!(source: "second", kind: "author", original_id: guest.id)
    author_reference = ImportReference.find_by!(source: "second", kind: "author", original_id: author.id)
    assert_equal "Guest on holiday", guest_reference.original_name
    assert_equal "Márta López", author_reference.original_name
    guest_identity = ArchiveIdentity.find_by!(member_id: guest_reference.local_id)
    assert_equal "guest", guest_identity.status
    refute guest_identity.eligible?
    refute ArchiveIdentity.pending.exists?(id: guest_identity.id)
    second_identity = ArchiveIdentity.find_by!(member_id: author_reference.local_id)
    assert second_identity.eligible?
    assert_equal "member@example.test", second_identity.contact
    assert_equal "Older alias", second_identity.earlier_name
    refute_includes second_identity.ciphertext_for(:earlier_name), "Older alias"
    assert_nil second_identity.member.email
    refute_includes second_identity.ciphertext_for(:contact), "member@example.test"
    assert Avatar.exists?(member_id: guest_reference.local_id)
    assert ForumWatch.exists?(member_id: guest_reference.local_id)
    assert Membership.exists?(member_id: guest_reference.local_id)

    third = package_directory("third")
    BoardMove::Export.run(third)
    guest_record = nil
    BoardMove::Package.new(third).each do |row|
      guest_record = row if row["type"] == "member" && row["id"] == guest_reference.local_id
    end
    assert_equal "guest", guest_record.fetch("status")
    assert_equal "Guest on holiday", guest_record.fetch("original_name")
  end

  test "a MyBB standing hold survives a second move without creating a penalty or permitting a claim" do
    source = package_directory("mybb")
    BoardMove::Package.new(source).write("mybb18") do |records|
      BoardTransfer.new_file(records.discussions) do |out|
        discussion = BoardTransfer::Writer.new(out, "mybb18")
        discussion.add("forum", id: 1, name: "Old discussions")
        discussion.finish
      end
      records.add("section", id: 1, name: "Club", position: 1)
      records.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "review")
      records.add("member", id: 4, name: "Reader", time: Time.current.to_i, signature: "", status: "active")
      records.add("member", id: 5, name: "Writer", time: Time.current.to_i, signature: "", status: "restricted")
      records.add("issue", kind: "account_standing", id: 0, reason: "Review source account controls")
    end

    owner = create_member(name: "Host", role: "owner")
    import(source, "club")
    assert ArchiveIdentity.find_by!(member: Member.find_by!(name: "Reader")).eligible?
    held = ArchiveIdentity.find_by!(member: Member.find_by!(name: "Writer"))
    destination = package_directory("again")
    BoardMove::Export.run(destination)
    import(destination, "again")
    copied = ImportReference.find_by!(source: "again", kind: "author", original_id: held.member_id)
    [held, ArchiveIdentity.find_by!(member_id: copied.local_id)].each do |identity|
      assert_equal "restricted", identity.status
      assert_includes identity.claim_holds, :source_restricted
      assert_raises(ArchiveIdentity::Unavailable) { identity.issue!(owner, "correct horse battery staple") }
      assert_nil identity.reload.claim_digest
      refute identity.member.login_allowed?
      refute Sanction.exists?(member_id: identity.member_id)
      refute ForumBan.exists?(member_id: identity.member_id)
    end
  end

  test "claimed identities use current account standing and a closed record cannot become claimable" do
    active = create_member(name: "Restored")
    ImportReference.create!(source: "old-board", kind: "claimed_author", original_id: 12, local_id: active.id, original_name: active.name)
    ArchiveIdentity.create!(member: active, status: "active", claimed_at: Time.current)
    active.update!(suspended_at: Time.current)

    closed = create_member(name: "Former")
    ImportReference.create!(source: "old-board", kind: "claimed_author", original_id: 13, local_id: closed.id, original_name: closed.name)
    ArchiveIdentity.create!(member: closed, status: "active", claimed_at: Time.current)
    AccountClosure.reapply!(closed, confirmation: closed.name)
    assert closed.closed?
    assert_not ArchiveIdentity.exists?(member: closed)
    # Even imported metadata retained by an old tool must never override a
    # permanently closed account's current state.
    ArchiveIdentity.create!(member: closed, status: "active", claimed_at: Time.current, contact: "removed@example.test")
    ImportReference.create!(source: "earlier", kind: "author", original_id: 50, local_id: closed.id, original_name: "Earlier")

    forum = Category.create!(name: "Club").forums.create!(name: "Discussion")
    forum.start_topic(active, "Past", "Earlier message")
    forum.start_topic(closed, "Former contribution", "Keep this")
    destination = package_directory("standing")
    BoardMove::Export.run(destination)
    statuses = {}
    BoardMove::Package.new(destination).each do |row|
      next unless row["type"] == "member"
      statuses[row["id"]] = row["status"]
      if row["id"] == closed.id
        assert_nil row["email"]
        assert_nil row["original_name"]
      end
    end
    assert_equal "restricted", statuses.fetch(active.id)
    assert_equal "restricted", statuses.fetch(closed.id)
    import(destination, "standing")
    transferred_id = ImportReference.find_by!(source: "standing", kind: "author", original_id: closed.id).local_id
    transferred = ArchiveIdentity.find_by!(member_id: transferred_id)
    assert_equal "restricted", transferred.status
    refute transferred.eligible?
  end

  private

  def package_directory(name)
    @scratch.join(name).tap { |directory| directory.mkdir(0o700) }
  end

  def import(directory, source)
    review = BoardMove::Import.new(directory, source: source)
    review.run
    BoardMove::Import.new(directory, source: source).run(apply: review.approval)
  end
end

class NativeGuestAttributionTest < ActiveSupport::TestCase
  # Capture the actual fields sent to the native writer without opening a
  # MariaDB connection or relying on a populated destination installation.
  class DestinationFixture
    Result = Struct.new(:rows)
    attr_reader :inserts, :updates

    def initialize
      @inserts = []
      @updates = []
    end

    def table_names = %w[topics threads]

    def query(sql)
      return Result.new([["views", "int unsigned"]]) if sql == "SHOW COLUMNS FROM {prefix}threads"
      if sql == "SHOW COLUMNS FROM {prefix}topics"
        return Result.new([["num_views", "int unsigned"], ["topic_views", "int unsigned"]])
      end
      return Result.new([[255, 1020, "utf8mb4"]]) if sql.include?("character_maximum_length,character_octet_length,character_set_name")
      return Result.new([["varchar", 32]]) if sql.include?("column_name='post_checksum'")
      if sql.include?("SELECT column_name FROM information_schema.columns")
        columns = sql.include?("{prefix}members") ? %w[show_online] : %w[user_allow_viewonline user_allow_viewemail invisible hideemail]
        return Result.new(columns.map { |name| [name] })
      end
      return Result.new([[1]]) if sql.include?("FROM information_schema.columns")
      Result.new(sql.include?("X'#{'archive_dup'.unpack1('H*')}'") ? [[1]] : [])
    end

    def insert(table, attributes)
      @inserts << [table, attributes]
      @inserts.size + 10
    end

    def update(table, key, id, fields)
      @updates << [table, key, id, fields]
    end
  end

  test "new destination accounts are hidden from online lists" do
    {
      "phpbb33" => { user_allow_viewonline: 0, user_allow_viewemail: 0 },
      "smf21" => { show_online: 0 },
      "mybb18" => { invisible: 1, hideemail: 1 }
    }.each do |engine, fields|
      db = DestinationFixture.new
      accounts = BoardMove::NativeAccounts.new(db, engine, "b" * 64)
      accounts.add("id" => 4, "name" => "Reader", "status" => "active", "time" => Time.current.to_i)
      assert_equal fields, db.inserts.fetch(0).last.slice(*fields.keys)
      assert_empty db.updates
    end
  end

  test "native guest posts retain their labels and anonymous attribution even when a reserved handle collides" do
    {
      "phpbb33" => ["posts", :poster_id, :post_username, 1],
      "smf21" => ["messages", :id_member, :poster_name, 0],
      "mybb18" => ["posts", :uid, :username, 0]
    }.each do |engine, (table, author_field, name_field, guest_id)|
      db = DestinationFixture.new
      accounts = BoardMove::NativeAccounts.new(db, engine, "a" * 64)
      accounts.add("id" => 1, "name" => "archive_dup", "original_name" => "Guest on holiday",
        "status" => "guest", "time" => Time.current.to_i)
      assert accounts.ids.fetch(1).positive?
      assert accounts.aliases.key?(1)
      target = BoardMove::NativeTarget.new(db, engine)
      {
        subjects: BoardTransfer::PostSubjects.new(db, engine),
        topic_views: BoardTransfer::TopicViews.new(db, engine),
        photos: BoardMove::NativeInlinePhotos.new(db, engine, nil, issue: ->(*) { flunk "Unexpected photo issue" }),
        accounts: accounts, topic: { "id" => 8, "title" => "History", "pinned" => false, "locked" => false },
        forum: 4, forum_posts: 0, forum_topics: 0, topics: {}, topic_parents: {}, posts: {}, photo_owners: { 12 => nil }
      }.each { |field, value| target.instance_variable_set("@#{field}", value) }
      row = { "id" => 12, "author" => 1, "name" => "Guest on holiday", "body" => "Guest post", "time" => Time.current.to_i }
      target.send(:add_post, row)
      target.send(:finish_topic)
      inserted = db.inserts.find { |name, _| name == table }.last
      topic_row = db.inserts.find { |name, _| %w[topics threads].include?(name) }.last
      count_field = { "phpbb33" => "topic_views", "smf21" => "num_views", "mybb18" => "views" }
      assert_equal 0, topic_row.fetch(count_field.fetch(engine))
      assert_equal 4, target.instance_variable_get(:@topic_parents).fetch(8)
      assert_equal guest_id, inserted.fetch(author_field)
      assert_equal Digest::MD5.hexdigest("Guest post"), inserted.fetch(:post_checksum) if engine == "phpbb33"
      assert_equal "Guest on holiday", inserted.fetch(name_field)
      assert_equal "History", inserted.fetch(engine == "phpbb33" ? :post_subject : :subject)
      assert_equal guest_id, target.instance_variable_get(:@photo_owners).fetch(12).fetch(:member_id)
      accounts.recount
      assert_empty db.updates.select { |name, _, _, _| %w[users members].include?(name) }
    end
  end
end
