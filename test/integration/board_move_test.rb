require "test_helper"

class BoardMoveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @writer = create_member(name: "Author")
    @owner = create_member(name: "Host", role: "owner")
    @top = Category.create!(name: "Club").forums.create!(name: "Pictures")
    @forum = @top.category.forums.create!(name: "Private", parent: @top, position: 2, access_mode: "staff")
    topic = @forum.start_topic(@writer, "Café", "Look at this")
    topic.update!(view_count: 77_101)
    other = @top.start_topic(@owner, "Europe", "Hi")
    @poll = Poll.create!(topic: topic, question: "When?", options: %w[Now Later], member: @writer)
    @poll.votes.create!(member: @writer, choice: 2)
    @poll.votes.create!(member: @owner, choice: 2)
    TopicFollow.create!(topic: other, member: @writer, kind: "bookmark")
    PrivateMessage.create!(sender: @writer, recipient: @owner, body: "private", subject: "Legacy café <trip>", submission_key: SecureRandom.hex(16))
    photo = File.open(file_fixture("landscape.png"), "rb") { |f| BoardImage.process!(f) }
    picture = PostImage.create!(post: topic.posts.first, member: @writer, jpeg: photo, alt_text: "La costa")
    topic.posts.first.update_columns(markup: "markdown", body: "Café\n{{photo:#{picture.id}}}")
    Avatar.create!(member: @writer, jpeg_data: photo)
    ReadMark.create!(member: @writer, topic: topic, post_id: topic.posts.first.id)
    ForumWatch.create!(member: @writer, forum: @top)
    ForumMute.create!(member: @owner, forum: @forum)
    MessageBlock.create!(member: @writer, blocked: @owner)
    MemberIgnore.create!(member: @owner, ignored: @writer)
    ConversationArchive.create!(member: @writer, peer: @owner)
    ConversationIgnore.create!(member: @owner, peer: @writer)
    Draft.create!(member: @writer, destination: topic, body: "Still working", submission_key: SecureRandom.hex(16), version: SecureRandom.hex(16))
    @counts = BoardMove::Export.run(@root)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "private move preserves trees, votes, media, private participants and subscriptions" do
    assert_equal 2, @counts["member"]
    assert_equal 1, @counts["message"]
    assert_equal 1, @counts["image"]
    refute_match(/password_digest|otp_secret|reset_nonce/, @root.join("records.jsonl").read)
    job = importer
    assert_no_difference ["Forum.count", "Member.count", "PrivateMessage.count", "PostImage.count"] do
      job.run
    end
    assert_raises(BoardTransfer::Invalid) { importer("changed").run(apply: job.approval) }
    assert_no_difference ["Alert.count", "Member.directory.count"] do
      importer.run(apply: job.approval)
    end
    forum = Forum.find(ImportReference.find_by!(kind: "forum", original_id: @forum.id).local_id)
    assert_equal 77_101, forum.topics.sole.view_count
    assert_equal "Pictures", forum.parent.name
    assert_equal "Club", forum.category.name
    refute Category.exists?(name: "Imported · city")
    assert_equal "staff", forum.access_mode
    assert_not_includes Forum.visible_to(nil), forum
    assert_not_includes Forum.visible_to(@writer), forum
    author = forum.posts.sole.member
    refute author.login_allowed?
    assert_equal @writer.email, ArchiveIdentity.find_by!(member: author).contact
    refute_equal @writer.name, author.name
    assert_nil author.email
    image = PostImage.where(member: author).sole
    assert_equal "La costa", image.alt_text
    assert_equal "markdown", image.post.markup
    assert_equal "Café\n{{photo:#{image.id}}}", image.post.body
    assert Avatar.exists?(member: author)
    assert_equal "bookmark", TopicFollow.where(member: author).sole.kind
    pm = PrivateMessage.where(sender: author).sole
    assert_equal "private", pm.body
    assert_equal "Legacy café <trip>", pm.subject
    refute_includes pm.subject_before_type_cast, "Legacy café"
    refute_equal @owner, pm.recipient
    refute pm.recipient.staff?
    refute ArchiveIdentity.find_by!(member: pm.recipient).eligible?
    assert ArchiveIdentity.find_by!(member: author).eligible?
    assert_equal 7, @counts["preference"]
    assert_equal forum.posts.sole.id, ReadMark.where(member: author).sole.post_id
    assert_equal forum.parent, ForumWatch.where(member: author).sole.forum
    assert ForumMute.exists?(member: pm.recipient, forum: forum)
    assert MemberIgnore.exists?(member: pm.recipient, ignored: author)
    assert MessageBlock.exists?(member: author, blocked: pm.recipient)
    assert ConversationArchive.exists?(member: author, peer: pm.recipient)
    assert ConversationIgnore.exists?(member: pm.recipient, peer: author)
    assert_equal "Still working", Draft.find_by!(member: author, destination: forum.topics.sole).body
    report = BoardMove::Inventory.report(@root)
    assert_equal 2, report[:source_table_rows]["members"]
    receipt = MoveReceipt.find_by!(source: "city")
    assert_equal job.outcomes, receipt.outcomes
    assert_equal 7, receipt.retained("preference")
    assert_equal 1, receipt.retained("avatar")
    assert_equal 1, receipt.retained("message")
    assert_equal 1, receipt.retained("draft")
    assert_equal 2, receipt.retained("member")
    assert_equal 0, receipt.retained("history")
    assert_equal report[:table_review], receipt.review
    assert_equal report[:checksum], receipt.checksum
    assert_equal 2, receipt.review[:partial_mapping]["members"]
    assert_empty receipt.review[:source_minus_package]
    assert_not_includes receipt.to_json, @writer.email
    assert_equal 1, report[:forum_totals][@top.id]["topic"]
    assert_not_includes report.to_json, "Still working"
    history = Poll.find_by!(topic: forum.topics.sole)
    assert history.closed?
    assert_equal({1 => 0, 2 => 2}, history.results)
    assert_empty history.votes
    assert_raises(BoardTransfer::Invalid) { importer.run(apply: job.approval) }
  end

  test "tampering and unsafe media fail without writing a partial tree" do
    job = importer
    job.run
    file = @root.children.find { |path| path.basename.to_s.size == 64 }
    assert_no_difference ["Post.count", "ImportReference.count", "Member.count", "Poll.count"] do
      file.binwrite("bad image")
      assert_raises(BoardTransfer::Invalid) { importer.run(apply: job.approval) }
      file.unlink
      File.symlink(@root.join("records.jsonl"), file)
      assert_raises(BoardTransfer::Invalid) { importer.run(apply: job.approval) }
      records = @root.join("records.jsonl")
      records.write(records.read.sub("private", "changed"))
      assert_raises(BoardTransfer::Invalid) { importer.run(apply: job.approval) }
    end
  end

  test "review totals group repeated warnings and never display arbitrary text as headings" do
    warnings = ["profile", "access_rule", "message", "access_rule", nil, "user supplied heading"].map do |kind|
      { "kind" => kind, "reason" => "detail" }
    end
    assert_equal({ "access_rule" => 2, "message" => 1, "other" => 2, "profile" => 1 },
      BoardMove::Inventory.warning_counts(warnings))
  end

  test "the owner can review original access without disclosing contact details" do
    trial = importer
    trial.run
    importer.run(apply: trial.approval)
    sign_in(@writer)
    get admin_import_audit_path("city")
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    # A large newer import must not hide an older receipt in the control panel.
    51.times do |index|
      ImportReference.create!(source: "newer", kind: "forum", original_id: index + 1, local_id: 50_000 + index)
    end
    get admin_transfer_path
    assert_select "a[href=?]", admin_import_audit_path("city")
    assert_select "a[href=?]", admin_import_audit_path("newer"), count: 1
    get admin_import_audit_path("city")
    assert_response :success
    assert_select "h2", /Transfer receipt/
    assert_select "#import-summary", /Forums 2 · Topics 2 · Posts 2/
    assert_select "#import-summary", /Photos 1 · Files 0 · Polls 1/
    assert_select "#import-summary", /Earlier guest access is unknown/
    assert_select "summary", /Received and kept/
    assert_select ".move-receipt dd", /7 received · 7 kept/
    assert_select ".move-receipt p", /1 unpublished forum draft kept/
    assert_select "code", trial.package.approval
    assert_not_includes response.body, "Still working"
    assert_select "li", /Hidden from guests/
    assert_select "p", /access_mode = staff/
    MoveReceipt.find_by!(source: "city").update!(outcomes: {})
    get admin_import_audit_path("city")
    assert_response :success
    assert_select ".move-receipt p", /older receipt/
    assert_select "#import-summary", /No detailed receipt/
    assert_not_includes response.body, "unpublished forum draft kept"
    assert_not_includes response.body, @writer.email
  end

  test "inventory flags extension tables and accounts outside the private package" do
    tables = {"members" => 5, "messages" => 9, "topics" => 3, "custom_gallery" => 2, "empty" => 0}
    counts = {"member" => 5, "post" => 8, "topic" => 3}
    report = BoardMove::Inventory.review("smf21", tables, counts)
    assert_equal({"messages" => 1}, report[:source_minus_package])
    assert_equal({"custom_gallery" => 2}, report[:no_mapping])
    assert_equal 5, report[:partial_mapping]["members"]
    assert_equal({"users" => 2}, BoardMove::Inventory.review("phpbb33", {"users" => 7}, counts)[:source_minus_package])
    assert_equal({"threads" => 1}, BoardMove::Inventory.review("mybb18", {"threads" => 4}, counts)[:source_minus_package])
    assert_raises(BoardTransfer::Invalid) { BoardMove::Inventory.add_table!(tables, "table" => "members", "rows" => 0) }
    assert_raises(BoardTransfer::Invalid) { BoardMove::Inventory.add_table!(tables, "table" => "new", "rows" => -1) }
  end

  test "a stopped clone resumes exactly once at a durable boundary" do
    trial = importer
    trial.run
    staged = -> { BoardMove::StagedImport.new(@root, source: "city") }
    assert_raises(BoardTransfer::Invalid) { staged.call.resume!(apply: "wrong") }
    assert_empty MoveCheckpoint.all
    assert_raises(Interrupt) do
      staged.call.resume!(apply: trial.approval, batch_size: 2) { raise Interrupt }
    end
    assert_equal 3, MoveCheckpoint.sole.processed
    assert_equal 1, ImportReference.where(kind: "post").count
    assert_no_difference "Member.count" do
      staged.call.resume!(apply: trial.approval, batch_size: 1)
    end
    assert_empty MoveCheckpoint.all
    assert_equal [0, 77_101], Topic.where(id: ImportReference.where(kind: "topic").select(:local_id)).order(:view_count).pluck(:view_count)
    assert_equal 2, ImportReference.where(kind: "post").count
    assert_equal 2, ImportReference.where(kind: "forum").count
    assert_equal 2, ImportReference.where(kind: "author").count
    assert_equal 2, PrivateMessage.count
    assert_raises(BoardTransfer::Invalid) { staged.call.resume!(apply: trial.approval) }
  end

  private

  def importer(source = "city")
    BoardMove::Import.new(@root, source: source)
  end
end
