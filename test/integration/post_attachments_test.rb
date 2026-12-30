require "test_helper"

class PostAttachmentsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @author = create_member(name: "Walker")
    @forum = Category.create!(name: "Club").forums.create!(name: "Holidays")
    @topic = @forum.start_topic(@author, "Trip", "A guide")
    @post = @topic.posts.first
    @bytes = "\x00\xffsynthetic field notes".b
    @attachment = PostAttachment.hold!(@post, "../../Notes\u202e.pdf", @bytes)
    @url = post_attachment_path(@post, @attachment)
    @setting = ENV["RUBYBOARD_LEGACY_SOURCE"]
  end

  teardown { ENV["RUBYBOARD_LEGACY_SOURCE"] = @setting }

  test "only an owner may inspect, confirm and later withdraw a file" do
    get @url
    assert_response :not_found
    get topic_path(@topic)
    assert_not_includes response.body, "Notes.pdf"
    get admin_attachments_path
    assert_redirected_to new_session_path
    sign_in(@author)
    get admin_attachments_path
    assert_response :forbidden
    post inspect_file_admin_attachment_path(@attachment)
    assert_response :forbidden
    patch admin_attachment_path(@attachment), params: { decision: "release", verified: 1, review: @attachment.review_token }
    assert_response :forbidden
    assert_nil @attachment.reload.released_at
    delete session_path
    sign_in(@owner)
    get admin_attachments_path
    assert_response :ok
    assert_select "bdi", "Notes.pdf"
    token = css_select('input[name="review"]').first["value"]
    post inspect_file_admin_attachment_path(@attachment)
    assert_delivery("unverified")
    patch admin_attachment_path(@attachment), params: { decision: "release", review: token }
    assert_nil @attachment.reload.released_at
    patch admin_attachment_path(@attachment), params: { decision: "release", verified: 1, review: token }
    assert_response :see_other
    assert @attachment.reload.released_at
    assert_equal "release_attachment", ModerationEvent.sole.action
    get @url
    assert_delivery("attachment")
    get admin_attachments_path(filter: "released")
    assert_select "button", "Return to hold"
    patch admin_attachment_path(@attachment), params: { decision: "hold", review: token }
    assert @attachment.reload.released_at
    patch admin_attachment_path(@attachment), params: { decision: "hold", review: @attachment.review_token }
    assert_nil @attachment.reload.released_at
    get @url
    assert_response :not_found
    assert_equal "hold_attachment", ModerationEvent.last.action
  end

  test "a move or timeout invalidates the signed release form" do
    token = @attachment.review_token
    other = @forum.category.forums.create!(name: "Next board")
    @topic.update!(forum: other)
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.review!(@owner, token: token, release: true) }
    token = @attachment.reload.review_token
    other.update!(access_mode: "members")
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.review!(@owner, token: token, release: true) }
    token = @attachment.reload.review_token
    travel 31.minutes do
      assert_raises(ActiveRecord::StaleObjectError) { @attachment.review!(@owner, token: token, release: true) }
    end
    assert_nil @attachment.reload.released_at
    assert_empty ModerationEvent.all
  end

  test "edits to the reviewed post and topic invalidate a file confirmation" do
    token = @attachment.review_token
    @post.update!(body: "New context for the file")
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.review!(@owner, token: token, release: true) }
    token = @attachment.reload.review_token
    @topic.update!(title: "A different title")
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.review!(@owner, token: token, release: true) }
    assert_nil @attachment.reload.released_at
    assert_empty ModerationEvent.all
    @attachment.review!(@owner, token: @attachment.reload.review_token, release: true)
    assert @attachment.reload.released_at
  end

  test "only changes to the accessible audience or relevant forum policy invalidate a review" do
    parent_group = Group.create!(name: "Parent readers")
    child_group = Group.create!(name: "Child readers")
    unrelated_group = Group.create!(name: "Other club")
    reader = create_member(name: "Reader")
    @forum.update!(access_mode: "groups")
    @forum.forum_grants.create!(audience: "group", group: parent_group, can_view: true, can_read: true)
    child = @forum.category.forums.create!(parent: @forum, name: "Private album", access_mode: "groups")
    child.forum_grants.create!(audience: "group", group: child_group, can_view: true, can_read: true)
    untouched = @forum.category.forums.create!(name: "Unrelated board")
    @topic.update!(forum: child)

    token = @attachment.reload.review_token
    original = AttachmentReviewPolicy.new.version(child)
    unrelated_group.members << reader
    parent_group.members << reader
    untouched.update!(access_mode: "staff")
    assert_not ForumAccess.new(reader).allowed?(child.id, :read)
    assert_equal original, AttachmentReviewPolicy.new.version(child)
    child_group.members << reader
    assert ForumAccess.new(reader).allowed?(child.id, :read)
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.review!(@owner, token: token, release: true) }

    token = @attachment.reload.review_token
    reader.update!(suspended_at: Time.current)
    assert_not ForumAccess.new(reader).allowed?(child.id, :read)
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.review!(@owner, token: token, release: true) }
    assert_empty ModerationEvent.all
    assert_nil @attachment.reload.released_at

    # A true audience change must expire the old confirmation, but adding
    # inactive or unrelated group members must not keep an owner from review.
    policy = AttachmentReviewPolicy.new
    version = policy.version(child)
    assert_no_queries { assert_equal version, policy.version(child) }
    @attachment.review!(@owner, token: @attachment.reload.review_token, release: true)
    assert @attachment.reload.released_at
  end

  test "known active files that return on hold cannot be released even after inspection" do
    executable = PostAttachment.hold!(@post, "program.exe", "Synthetic program label")
    disguised = PostAttachment.hold!(@post, "fixture.txt", "\x00\xff<script>block()</script>".b)
    sign_in(@owner)
    get admin_attachments_path
    assert_response :ok
    [executable, disguised].each do |file|
      post inspect_file_admin_attachment_path(file)
      assert_response :ok
      assert_equal file.verified_bytes, response.body.b
      patch admin_attachment_path(file), params: { decision: "release", verified: 1, review: file.review_token }
      assert_redirected_to admin_attachments_path
      assert_includes flash[:alert], "Active or executable files must stay on hold"
      assert_nil file.reload.released_at
      get post_attachment_path(@post, file)
      assert_response :not_found
    end
    assert_empty ModerationEvent.all

    # An existing release from an older board can still be withdrawn.
    executable.update_column(:released_at, Time.current)
    executable.review!(@owner, token: executable.reload.review_token, release: false)
    assert_nil executable.reload.released_at
    assert_raises(PostAttachment::ActiveFile) { executable.review!(@owner, token: executable.review_token, release: true) }

    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      BoardMove::Export.run(root)
      trial = BoardMove::Import.new(root, source: "held-return")
      trial.run
      BoardMove::Import.new(root, source: "held-return").run(apply: trial.approval)
      id = ImportReference.find_by!(source: "held-return", original_id: disguised.id, kind: "attachment").local_id
      returned = PostAttachment.find(id)
      assert_nil returned.released_at
      assert_equal disguised.verified_bytes, returned.verified_bytes
      assert_raises(PostAttachment::ActiveFile) { returned.review!(@owner, token: returned.review_token, release: true) }
    end
  end

  test "discarding a held attachment requires owner consent, reason and a bound confirmation" do
    other = PostAttachment.hold!(@post, "spare.txt", "Spare file")
    ImportReference.create!(source: "club", original_id: 38, local_id: @attachment.id, kind: "attachment")
    token = @attachment.discard_token
    sign_in(@author)
    delete admin_attachment_path(@attachment), params: { confirmed: 1, reason: "Do not keep", discard_review: token }
    assert_response :forbidden
    assert PostAttachment.exists?(@attachment.id)
    delete session_path

    sign_in(@owner)
    get admin_attachments_path
    assert_select "details.discard-held-file summary", text: "Discard held file"
    token = css_select('input[name="discard_review"]').first["value"]
    delete admin_attachment_path(@attachment), params: { reason: "Do not keep", discard_review: token }
    assert_includes flash[:alert], "Confirm that you want to permanently discard"
    delete admin_attachment_path(@attachment), params: { confirmed: 1, reason: "  ", discard_review: token }
    assert_includes flash[:alert], "Enter a reason"
    delete admin_attachment_path(@attachment), params: { confirmed: 1, reason: "x" * (PostAttachment::DISCARD_REASON_LIMIT + 1), discard_review: token }
    assert_includes flash[:alert], "Enter a reason"
    delete admin_attachment_path(@attachment), params: { confirmed: 1, reason: "Do not keep", discard_review: @attachment.review_token }
    assert_includes flash[:alert], "confirmation expired"
    assert PostAttachment.exists?(@attachment.id)
    assert_empty ModerationEvent.all

    old_usage = MediaBudget.used
    assert_difference "PostAttachment.count", -1 do
      delete admin_attachment_path(@attachment), params: { confirmed: 1, reason: "No consent to keep this file", discard_review: token }
      assert_redirected_to admin_attachments_path
    end
    assert_equal old_usage - @bytes.bytesize, MediaBudget.used
    event = ModerationEvent.sole
    assert_equal [@owner.id, @post.id, "discard_attachment"], [event.actor_id, event.target_id, event.action]
    assert_includes event.reason, "Discarded held attachment ##{@attachment.id}. No consent to keep this file"
    assert_not_includes event.reason, @attachment.name
    assert Post.exists?(@post.id)
    assert PostAttachment.exists?(other.id)
    get @url
    assert_response :not_found
    get "/imported/club/attachment/38"
    assert_response :not_found
    get moderation_log_path
    assert_response :ok
    assert_includes response.body, "No consent to keep this file"
  end

  test "a hidden post can be kept hidden while its original files are returned to hold or discarded" do
    held = PostAttachment.hold!(@post, "Held copy.txt", "Held bytes")
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    hidden = PostRemoval.change!(@post, actor: @owner, revision: PostRemoval.revision(@post), restore: false, reason: "Review post")
    sign_in(@author)
    get admin_attachments_path(filter: "hidden")
    assert_response :forbidden
    post inspect_file_admin_attachment_path(held)
    assert_response :forbidden
    delete session_path
    sign_in(@owner)

    get admin_attachments_path
    assert_select ".attachment-review", count: 0
    get admin_attachments_path(filter: "hidden")
    assert_response :ok
    assert_select ".attachment-review", count: 2
    assert_select "button", text: "Return to hold", count: 1
    assert_select "button", text: "Release file", count: 0
    assert_select "details.discard-held-file", count: 1
    assert_not_includes response.body, post_path(hidden)
    post inspect_file_admin_attachment_path(held)
    assert_response :ok
    assert_equal "Held bytes", response.body

    token = held.review_token(entry: hidden)
    patch admin_attachment_path(held), params: { decision: "release", verified: 1, review: token }
    assert_response :not_found
    assert_nil held.reload.released_at
    delete admin_attachment_path(@attachment), params: { confirmed: 1, reason: "Must put on hold first",
      discard_review: @attachment.reload.discard_token(entry: hidden), filter: "hidden" }
    assert_includes flash[:alert], "confirmation expired"
    assert PostAttachment.exists?(@attachment.id)

    token = @attachment.reload.review_token(entry: hidden)
    patch admin_attachment_path(@attachment), params: { decision: "hold", review: token, filter: "hidden" }
    assert_redirected_to admin_attachments_path(filter: "hidden")
    assert_nil @attachment.reload.released_at
    [held, @attachment].each do |file|
      token = file.reload.discard_token(entry: hidden)
      assert_difference "PostAttachment.count", -1 do
        delete admin_attachment_path(file), params: { confirmed: 1, reason: "No retained permission", discard_review: token, filter: "hidden" }
        assert_redirected_to admin_attachments_path(filter: "hidden")
      end
    end
    assert Post.removed.exists?(hidden.id)
    @post = PostRemoval.change!(hidden, actor: @owner, revision: PostRemoval.revision(hidden), restore: true, reason: "Checked")
    assert_empty PostAttachment.where(post: @post)
    get @url
    assert_response :not_found
  end

  test "a stale discard cannot erase a newly released and re-held file" do
    token = @attachment.discard_token
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.discard!(@owner, token: token, reason: "Stale") }
    @attachment.review!(@owner, token: @attachment.review_token, release: false)
    assert_raises(ActiveRecord::StaleObjectError) { @attachment.discard!(@owner, token: token, reason: "Stale") }
    assert_nil @attachment.reload.released_at
    assert PostAttachment.exists?(@attachment.id)
    assert_equal %w[release_attachment hold_attachment], ModerationEvent.order(:id).pluck(:action)
  end

  test "every download and old link checks the file and current post visibility" do
    ImportReference.create!(source: "club", original_id: 38, local_id: @attachment.id, kind: "attachment")
    photo = PostImage.create!(post: @post, member: @author, alt_text: "Day 1", jpeg: "photo")
    ImportReference.create!(source: "club", original_id: 40, local_id: photo.id, kind: "image")
    links = {
      "phpbb" => "/download/file.php?id=38",
      "mybb" => "/attachment.php?aid=38",
      "smf" => "/index.php?action=dlattach;topic=100.0;attach=38"
    }
    links.each do |engine, link|
      ENV["RUBYBOARD_LEGACY_SOURCE"] = "#{engine}:club"
      get link
      assert_response :not_found
    end
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    links.each do |engine, link|
      ENV["RUBYBOARD_LEGACY_SOURCE"] = "#{engine}:club"
      get link
      assert_redirected_to @url
      follow_redirect!
      assert_delivery("attachment")
      get link.sub("38", "40")
      assert_redirected_to post_image_path(@post, photo)
    end
    get topic_path(@topic)
    assert_select ".post-attachments a[href=?]", @url
    get post_attachment_path(@post.id + 1, @attachment)
    assert_response :not_found
    @forum.update!(access_mode: "staff")
    [@url, "/imported/club/attachment/38", "/imported/club/image/40", links.fetch("smf")].each do |url|
      get url
      assert_response :not_found
      assert_not_includes response.body, "Notes.pdf"
    end
    @forum.update!(access_mode: "public")
    @post.update_column(:removed_at, Time.current)
    get @url
    assert_response :not_found
    @post.update_column(:removed_at, nil)
    corrupt_payload
    get @url
    assert_response :not_found
  end

  test "the private move preserves files with their post and resets release decisions" do
    large = "x".b * (5.megabytes + 4)
    other = PostAttachment.hold!(@post, "holiday.zip", large)
    assert_equal large.bytesize + @bytes.bytesize, MediaBudget.used
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      counts = BoardMove::Export.run(root)
      assert_equal 2, counts["attachment"]
      assert_equal 2, BoardMove::Inventory.report(root)[:packaged]["attachment"]
      run = -> { BoardMove::Import.new(root, source: "club") }
      trial = run.call
      assert_no_difference "PostAttachment.count" do
        trial.run
      end
      assert_difference "PostAttachment.count", 2 do
        run.call.run(apply: trial.approval)
      end
      map = ImportReference.where(source: "club", kind: "attachment").pluck(:original_id, :local_id).to_h
      attachment = PostAttachment.find(map.fetch(@attachment.id))
      assert_nil attachment.released_at
      assert_equal @bytes, attachment.verified_bytes
      assert_equal large, PostAttachment.find(map.fetch(other.id)).verified_bytes
      assert_equal "A guide", attachment.post.body
      root.join(other.sha256).binwrite("tampered")
      assert_raises(BoardMove::Invalid) { BoardMove::Inventory.report(root) }
      assert_no_difference ["PostAttachment.count", "Member.count"] do
        assert_raises(BoardMove::Invalid) { BoardMove::Import.new(root, source: "damaged").run }
      end
    end
  end

  test "private import reports display-label normalization without exposing the original name" do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      stamp = Time.current.to_i
      BoardMove::Package.new(root).write("phpbb33") do |out|
        BoardTransfer.new_file(out.discussions) do |file|
          records = BoardTransfer::Writer.new(file, "phpbb33")
          records.add("forum", id: 1, name: "Gallery")
          records.add("topic", id: 1, title: "Synthetic album", pinned: false, locked: false)
          records.add("post", id: 1, author: 1, name: "Reader", time: stamp, body: "A file")
          records.finish
        end
        out.add("section", id: 1, name: "Club", position: 1)
        out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
        out.add("member", id: 1, name: "Reader", time: stamp, signature: "", status: "active")
        out.image("attachment", @bytes, id: 91, post: 1, name: "private-folder/Other\u202e.pdf", released: false)
      end
      trial = BoardMove::Import.new(root, source: "normalized")
      trial.run
      assert_equal({ "kind" => "attachment", "id" => 91, "reason" => "Attachment label normalized for display" }, trial.issues.sole)
      BoardMove::Import.new(root, source: "normalized").run(apply: trial.approval)
      id = ImportReference.find_by!(source: "normalized", original_id: 91, kind: "attachment").local_id
      returned = PostAttachment.find(id)
      assert_equal ["Other.pdf", @bytes], [returned.name, returned.verified_bytes]
      assert_nil returned.released_at
    end
  end

  test "a personal ZIP includes only released attachments on the member's readable posts" do
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    PostAttachment.hold!(@post, "hidden.txt", "secret")
    assert_equal ["files/#{@attachment.id}.bin"], downloaded_files(@author)
    assert_empty downloaded_files(@owner)
    @forum.update!(access_mode: "staff")
    assert_empty downloaded_files(@author)
  end

  test "a failed integrity check leaves the file on hold and tells the reviewer" do
    sign_in(@owner)
    token = @attachment.review_token
    corrupt_payload
    patch admin_attachment_path(@attachment), params: { decision: "release", verified: 1, review: token }
    assert_redirected_to admin_attachments_path
    assert_includes flash[:alert], "failed verification"
    assert_nil @attachment.reload.released_at
    assert_empty ModerationEvent.all
  end

  test "an empty historical post keeps its file, stays readable and can be moderated" do
    @post.update_column(:body, "")
    get topic_path(@topic)
    assert_response :ok
    assert_includes response.body, "The original post had no text."
    assert_not_includes response.body, "Notes.pdf"
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    get topic_path(@topic)
    assert_not_includes response.body, "The original post had no text."
    assert_select ".post-attachments a[href=?]", @url
    ["", "Long history " * 900].each do |body|
      @post.update_column(:body, body)
      hidden = PostRemoval.change!(@post, actor: @owner, revision: PostRemoval.revision(@post), restore: false, reason: "Review")
      get @url
      assert_response :not_found
      @post = PostRemoval.change!(hidden, actor: @owner, revision: PostRemoval.revision(hidden), restore: true, reason: "Checked")
      assert_equal body, @post.body
      get @url
      assert_delivery("attachment")
    end
    assert_not @topic.posts.new(member: @author, body: "").valid?
    assert_not @topic.posts.new(member: @author, body: "x" * 10_001).valid?
    assert_not @post.update(body: " ")
    assert_raises(BoardTransfer::Invalid) do
      BoardTransfer.original_body("body" => BoardTransfer::NO_TEXT, "empty_body" => "alt text")
    end
  end

  test "a fifth native photo stays with its original post as a file for review" do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      stamp = 1.day.ago.to_i
      bytes = Rails.root.join("public/icon.png").binread
      BoardMove::Package.new(root).write("smf21") do |out|
        BoardTransfer.new_file(out.discussions) do |file|
          text = BoardTransfer::Writer.new(file, "smf21")
          text.add("forum", id: 1, name: "Gallery")
          text.add("topic", id: 1, title: "Five views", pinned: false, locked: false)
          text.add("post", id: 1, author: 1, name: "Guide", time: stamp, body: "Holiday album")
          text.finish
        end
        out.add("section", id: 1, name: "Albums", position: 1)
        out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
        out.add("member", id: 1, name: "Guide", time: stamp, signature: "", status: "active")
        1.upto(5) { |id| out.image("image", bytes, id: id, post: 1, alt: "View #{id}") }
      end
      trial = BoardMove::Import.new(root, source: "album")
      assert_no_difference ["PostImage.count", "PostAttachment.count"] do
        trial.run
      end
      assert_equal 5, trial.issues.sole["id"]
      assert_includes trial.issues.sole["reason"], "retained for file review"
      BoardMove::StagedImport.new(root, source: "album").resume!(apply: trial.approval, batch_size: 1)
      reference = ImportReference.find_by!(source: "album", original_id: 5, kind: "attachment")
      held = PostAttachment.held.find(reference.local_id)
      assert_equal "Holiday album", held.post.body
      assert_equal 4, PostImage.where(post: held.post).count
      assert_equal BoardImage.process!(StringIO.new(bytes)), held.verified_bytes
      ENV["RUBYBOARD_LEGACY_SOURCE"] = "smf:album"
      get "/index.php?action=dlattach;topic=1.0;attach=5"
      assert_response :not_found
      dest = root.join("copy").tap { |path| path.mkdir(0o700) }
      assert_equal 2, BoardMove::Export.run(dest)["attachment"]
    end
  end

  test "an unreadable attachment does not cost a member the rest of their copy" do
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    corrupt_payload
    archive = PersonalArchive.new(@author).build
    Zip::File.open_buffer(archive.read) do |zip|
      assert_includes zip.read("My writing.txt"), "A guide"
      assert_includes zip.read("Start here.txt"), "failed verification"
      assert_not zip.find_entry("files/#{@attachment.id}.bin")
      attachment = zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.find { |r| r["type"] == "attachment" }
      assert_equal false, attachment["included"]
      assert_equal @attachment.id, attachment["id"]
    end
  ensure
    archive&.close
  end

  test "the portable owner copy carries verified released files and excludes holds" do
    @attachment.review!(@owner, token: @attachment.review_token, release: true)
    PostAttachment.hold!(@post, "hidden.txt", "secret")
    @forum.update!(access_mode: "staff")
    Dir.mktmpdir do |dir|
      destination = Pathname.new(dir).realpath.join("copy")
      counts = BoardExports::Portable.new(destination).run
      assert_equal 1, counts.fetch("post_attachments.jsonl")
      record = JSON.parse(destination.join("post_attachments.jsonl").read)
      assert_equal "Notes.pdf", record["name"]
      assert_equal @bytes, destination.join(record["file"]).binread
      assert_equal @attachment.sha256, record["sha256"]
      assert_equal [record["file"]], destination.glob("*.bin").map { |file| file.basename.to_s }
      assert_includes destination.join("SHA256SUMS").read, record["file"]
    end
  end

  private

  def corrupt_payload
    @attachment.reload
    PostAttachment.where(id: @attachment.id).update_all(payload: "\x00\x00".b, lock_version: @attachment.lock_version)
  end

  def downloaded_files(member)
    stream = PersonalArchive.new(member).build
    files = []
    Zip::File.open_buffer(stream.read) do |zip|
      files = zip.entries.map(&:name).grep(%r{\Afiles/})
      files.each { |name| assert_equal @bytes, zip.read(name).b }
    end
    files
  ensure
    stream&.close
  end

  def assert_delivery(prefix)
    assert_response :ok
    assert_equal @bytes, response.body.b
    assert_equal "application/octet-stream", response.media_type
    assert_match(/\Aattachment;/, response.headers["Content-Disposition"])
    assert_includes response.headers["Content-Disposition"], "#{prefix}-#{@attachment.id}.bin"
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
  end
end
