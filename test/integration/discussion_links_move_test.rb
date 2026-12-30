require "test_helper"

class DiscussionLinksMoveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @setting = ENV["RUBYBOARD_LEGACY_SOURCE"]
    @old = { "topic_alias" => { source: "camera", topic: 41, old_id: 723 },
      "post_alias" => { source: "camera", post: 67, old_id: 801 },
      "forum_alias" => { source: "camera", forum: 25, old_id: 42 } }
  end

  teardown do
    ENV["RUBYBOARD_LEGACY_SOURCE"] = @setting
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a moved topic and earlier links survive two imports and still enforce access" do
    first = package("original", @old.to_a + [["topic_alias", { topic: 41, old_id: 50 }]])
    returned = directory("reexport")
    ApplicationRecord.transaction(requires_new: true) do
      import(first, "garden")
      topic = Topic.where(board_pin: true).sole
      assert_equal "staff", topic.forum.access_mode
      assert_equal 2, MoveReceipt.sole.retained("topic_alias")
      assert_equal 4, LegacyAlias.count
      assert_equal topic.id, LegacyAlias.resolve!(source: "garden", kind: "topic", original_id: 50).local_id
      BoardMove::Export.run(returned)
      raise ActiveRecord::Rollback
    end

    # Occupy earlier local IDs. Only the transfer map may resolve a link.
    extra = Category.create!(name: "New").forums.create!(name: "Public", access_mode: "public")
    extra.start_topic(create_member, "Unrelated", "Open to all")
    import(returned, "weekend", staged: true)
    assert_equal 7, LegacyAlias.count
    topic = Topic.where(board_pin: true).sole
    assert_equal "Camera fair", topic.title
    assert_equal "staff", topic.forum.access_mode
    get forum_path(extra)
    assert_response :success
    assert_not_includes response.body, "Camera fair"
    ENV["RUBYBOARD_LEGACY_SOURCE"] = "phpbb:camera"
    links = {
      "/viewtopic.php?t=723" => topic, "/viewtopic.php?p=801" => topic.posts.sole,
      "/viewforum.php?f=42" => topic.forum, "/imported/camera/topic/723" => topic,
      "/imported/garden/topic/50" => topic, "/imported/garden/topic/41" => topic,
      "/imported/garden/post/67" => topic.posts.sole, "/imported/garden/forum/25" => topic.forum
    }
    links.each_key do |path|
      get path
      assert_response :not_found
    end
    topic.forum.update!(access_mode: "public")
    links.each do |path, record|
      get path
      assert_redirected_to record
    end
    get forum_path(extra)
    assert_includes response.body, "Camera fair"
    topic.forum.update!(access_mode: "staff")
    get "/viewtopic.php?t=723"
    assert_response :not_found
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(first, source: "camera").run }
    sign_in(create_member(name: "Host", role: "owner"))
    get admin_import_audit_path("weekend")
    assert_response :ok
    assert_select "summary", "Check earlier addresses"
    assert_select "a[href=?]", "/imported/camera/topic/723", text: "camera · Topic #723"
    assert_select "a[href=?]", "/imported/camera/post/801"
    assert_select "a[href=?]", "/imported/camera/forum/42"
    assert_select ".move-receipt p", /home forum/
    assert_not_includes response.body, "Camera fair"
  end

  test "merged topics follow the new local target when exporting earlier addresses" do
    topic = Category.create!(name: "Walks").forums.create!(name: "Hills").start_topic(create_member, "Merged", "Mountain")
    TopicRedirect.create!(old_id: 927, topic: topic)
    ImportReference.create!(source: "park", kind: "topic", original_id: 89, local_id: 927)
    path = directory("merged")
    BoardMove::Export.run(path)
    aliases = []
    BoardMove::Package.new(path).each { |row| aliases << row if row["type"] == "topic_alias" }
    assert_equal [{ "type" => "topic_alias", "topic" => topic.id, "old_id" => 89, "source" => "park" }], aliases
  end

  test "a source claimed after rehearsal invalidates approval and keeps its existing URLs" do
    path = package("conflict", @old.to_a)
    first = BoardMove::Import.new(path, source: "another")
    first.run
    ImportReference.create!(source: "camera", kind: "topic", original_id: 723, local_id: 7)
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "another").run(apply: first.approval) }
    second = BoardMove::Import.new(path, source: "another")
    second.run
    assert_equal 1, second.issues.count { |issue| issue["kind"] == "legacy_links" }
    BoardMove::Import.new(path, source: "another").run(apply: second.approval)
    assert_empty LegacyAlias.all
    assert_equal 7, LegacyAlias.resolve!(source: "camera", kind: "topic", original_id: 723).local_id
    assert_equal 1, MoveReceipt.sole.outcomes.dig("post_alias", "skipped")
    assert_equal "Camera fair", Topic.sole.title
  end

  test "reject attempts to substitute an outside ID or promote an unpinned thread" do
    bad = [
      ["topic_alias", { old_id: 41, topic: 41 }],
      ["topic_alias", { source: "camera", old_id: 77, topic: 7 }],
      ["post_alias", { source: "../camera", old_id: 33, post: 67 }],
      ["post_alias", { old_id: 8, post: 67 }],
      ["topic_alias", { source: "camera", old_id: -1, topic: 41 }],
      ["board_pin", { topic: 41 }],
      ["board_pin", { topic: 1 }]
    ]
    bad.each_with_index do |record, i|
      path = package("bad#{i}", [record])
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "club").run }
    end
    path = package("duplicate", @old.to_a * 2)
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "club").run }
    path = package("unpinned", [], pinned: false)
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "club").run }
    assert_empty LegacyAlias.all
    assert_empty Topic.all
  end

  private

  def import(path, source, staged: false)
    trial = BoardMove::Import.new(path, source: source)
    assert_no_difference %w[LegacyAlias.count Topic.count] do
      trial.run
    end
    if staged
      BoardMove::StagedImport.new(path, source: source).resume!(apply: trial.approval, batch_size: 1)
    else
      BoardMove::Import.new(path, source: source).run(apply: trial.approval)
    end
  end

  def directory(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def package(name, links, pinned: true)
    path = directory(name)
    BoardMove::Package.new(path).write("phpbb30") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "phpbb30")
        records.add("forum", id: 25, name: "Announcements")
        records.add("topic", id: 41, title: "Camera fair", pinned: pinned, locked: false)
        records.add("post", id: 67, author: 17, name: "Reader", time: 1_590_000_000, body: "Evening")
        records.finish
      end
      out.add("branch", id: 25, section: 0, parent: 0, position: 1, description: "", access: "review")
      out.add("member", id: 17, name: "Reader", time: 1_589_999_999, signature: "", status: "active")
      out.add("board_pin", topic: 41)
      links.each { |type, fields| out.add(type, **fields) }
    end
    path
  end
end
