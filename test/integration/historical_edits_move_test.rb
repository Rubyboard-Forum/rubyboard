require "test_helper"

class HistoricalEditsMoveTest < ActionDispatch::IntegrationTest
  setup do
    @scratch = Pathname.new(Dir.mktmpdir).realpath
    @stamp = 2.minutes.ago.to_i
    @owner = create_member(name: "Host", role: "owner")
  end

  teardown { FileUtils.remove_entry_secure(@scratch.to_s) }

  test "private imports preserve historical metadata, author-only history and subsequent edits without previous bodies" do
    source = package("native", { post: 9, time: @stamp + 20, count: 3, editor: 2, reason: "Public <reason> & date" })
    import(source, "native-edits")
    post = moved_post("native-edits", 9)
    editor = moved_member("native-edits", 2)
    historical = post.historical_edits.sole
    assert_equal [@stamp + 20, 3, editor.id, "Public <reason> & date"],
      [historical.edited_at.to_i, historical.edit_count, historical.editor_id, historical.reason]
    refute_includes historical.reason_before_type_cast, historical.reason
    assert_equal 0, post.revision_number
    assert_empty post.revisions
    assert_equal historical.edited_at, post.last_edited_at
    assert_equal @stamp, post.created_at.to_i

    author_identity = ArchiveIdentity.find_by!(member: post.member)
    code = author_identity.issue!(@owner, "correct horse battery staple")
    author = ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
    forum = post.topic.forum
    forum.update!(access_mode: "public")
    get topic_path(post.topic)
    assert_response :success
    assert_select ".post-actions span", text: "Edited"
    assert_select ".post-actions time"
    assert_select "a[href=?]", history_post_path(post), count: 0
    refute_includes response.body, "Public &lt;reason&gt;"

    sign_in(@owner)
    get history_post_path(post)
    assert_response :forbidden
    delete session_path
    self.post session_path, params: { email: author.name, password: "correct horse battery staple" }
    get history_post_path(post)
    assert_response :success
    assert_includes response.body, "Imported record of 3 edits"
    assert_includes response.body, "Public &lt;reason&gt; &amp; date"
    assert_includes response.body, editor.name
    assert_includes response.body, "No previous versions."

    # Historical rows do not consume optimistic edit revisions. Local edits
    # record the authenticated actor while older pre-migration revisions have
    # no independently verifiable actor.
    post.revisions.create!(body: "Old local snapshot", markup: "plain", created_at: Time.at(@stamp + 25))
    post.update_column(:revision_number, 1)
    post.revise!(author, "First local correction", revision: 1)
    post.staff_revise!(@owner, "Published final copy", markup: "plain", reason: "Private moderation note",
      revision: PostRemoval.revision(post.reload))
    assert_equal [nil, author.id, @owner.id], post.revisions.order(:id).pluck(:editor_id)
    assert_equal post.revisions.last.created_at, post.reload.last_edited_at
    get history_post_path(post)
    assert_response :success
    assert_includes response.body, "First local correction"
    refute_includes response.body, "Private moderation note"
    forum.update!(access_mode: "staff")
    get history_post_path(post)
    assert_response :not_found
    forum.update!(access_mode: "public")

    removed = post.topic.posts.create!(member: author, body: "Removed post content")
    removed.historical_edits.create!(edited_at: Time.current, edit_count: 1, reason: "Removed post edit reason")
    removed.update_column(:removed_at, Time.current)
    exported = directory("rubyboard")
    BoardMove::Export.run(exported)
    edits = []
    BoardMove::Package.new(exported).each { |row| edits << row if row["type"] == "edit" }
    assert_equal 4, edits.size
    assert_equal [post.id], edits.pluck("post").uniq
    assert_equal [editor.id, nil, author.id, @owner.id], edits.pluck("editor")
    assert_equal [3, 1, 1, 1], edits.pluck("count")
    assert_equal ["Public <reason> & date"], edits.filter_map { |row| row["reason"] }
    bytes = exported.join("records.jsonl").read + exported.join("discussions.jsonl").read
    refute_match(/Old local snapshot|First local correction|Initial discussion text|Private moderation note|Removed post content|Removed post edit reason/, bytes)
    assert_includes bytes, "Published final copy"

    import(exported, "second-edits")
    second = moved_post("second-edits", post.id)
    assert_empty second.revisions
    assert_equal post.last_edited_at.to_i, second.last_edited_at.to_i
    assert_equal 6, second.historical_edits.sum(:edit_count)
    assert_equal [moved_member("second-edits", editor.id).id, nil,
      moved_member("second-edits", author.id).id, moved_member("second-edits", @owner.id).id], second.historical_edits.order(:id).pluck(:editor_id)
  end

  test "invalid and unverified edit references fail the whole rehearsal" do
    [
      { post: 9, time: @stamp + 1, count: 1, editor: 999 },
      { post: 9, time: @stamp - 1, count: 1, editor: 2 },
      { post: 8, time: @stamp + 1, count: 1, editor: 2 },
      { post: 9, time: @stamp + 1, count: 1, editor: 2, body: "Previous data" }
    ].each_with_index do |record, index|
      source = package("invalid-#{index}", record)
      assert_no_difference %w[Member.count Forum.count Post.count HistoricalPostEdit.count] do
        assert_raises(BoardTransfer::Invalid) { BoardMove::Import.new(source, source: "invalid-#{index}").run }
      end
    end
  end

  private

  def directory(name)
    @scratch.join(name).tap { |path| path.mkdir(0o700) }
  end

  def package(name, edit)
    path = directory(name)
    package = BoardMove::Package.new(path)
    package.write("phpbb33") do |writer|
      BoardTransfer.new_file(package.discussions) do |out|
        discussions = BoardTransfer::Writer.new(out, "phpbb33")
        discussions.add("forum", id: 1, name: "Imported discussion")
        discussions.add("topic", id: 5, title: "Past edit", pinned: false, locked: false)
        discussions.add("post", id: 9, author: 1, name: "Author", body: "Initial discussion text", time: @stamp)
        discussions.finish
      end
      writer.add("section", id: 1, name: "Archive", position: 1)
      writer.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "review")
      %w[Author Editor].each_with_index do |handle, index|
        writer.add("member", id: index + 1, name: handle, time: @stamp - 100, signature: "", email: nil, status: "active")
      end
      writer.add("edit", **edit)
    end
    path
  end

  def import(directory, source)
    rehearsal = BoardMove::Import.new(directory, source: source)
    rehearsal.run
    BoardMove::Import.new(directory, source: source).run(apply: rehearsal.approval)
  end

  def moved_post(source, id)
    Post.find(ImportReference.find_by!(source: source, kind: "post", original_id: id).local_id)
  end

  def moved_member(source, id)
    Member.find(ImportReference.find_by!(source: source, kind: "author", original_id: id).local_id)
  end
end
