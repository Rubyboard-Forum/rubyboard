require "test_helper"

class ProtectedHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @scratch = Pathname.new(Dir.mktmpdir).realpath
    @old_key = ENV["HISTORY_KEY_FILE"]
    @key = @scratch.join("history.key")
    BoardMove::HistoryCipher.generate(@key)
    ENV["HISTORY_KEY_FILE"] = @key.to_s
    @owner = create_member(name: "Host", role: "owner")
    @reporter = create_member(name: "Witness")
    @author = create_member(name: "Writer")
    @forum = Category.create!(name: "Club").forums.create!(name: "Talk", access_mode: "public")
    @topic = @forum.start_topic(@author, "Discussion", "Original <script>old()</script>")
    @post = @topic.posts.sole
    @report = Report.submit!(@reporter, @post.id, category: "spam", details: "Private concern", revision: 0)
    @report.claim!(@owner)
    @report.add_note!(@owner, "Confidential review")
    @report.resolve!(@owner, disposition: "warning", reason: "Watch your language")
    @report.appeal_warning!(@author, "Please reconsider")
    @post.staff_revise!(@owner, "Public revision", markup: "plain", reason: "Staff correction",
      revision: PostRemoval.revision(@post))
    @removed = @topic.posts.create!(member: @author, body: "Hidden reply")
    @removed.historical_edits.create!(edited_at: Time.current, edit_count: 2, reason: "Hidden edit reason")
    @removed.update_column(:removed_at, Time.current)
    PostReview.create!(member: @author, forum: @forum, topic: @topic, submission_key: "never-transfer",
      payload: JSON.generate(body: "Unpublished note", markup: "plain"))
    Sanction.create!(actor: @owner, member: @author, kind: "lift", reason: "Private sanction")
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @old_key
    FileUtils.remove_entry_secure(@scratch.to_s)
  end

  test "protected history returns without replay, leaked staff information or changed identity" do
    dir = export("first")
    refute_match(/Original|Hidden reply|Hidden edit reason|Private concern|Confidential review|Staff correction|Unpublished note|Private sanction|Please reconsider/, bytes(dir))
    assert_includes bytes(dir), "Public revision"
    reviewed = @scratch.join("readable.jsonl")
    counts = BoardMove::HistoryReview.write(dir, reviewed)
    assert_equal %w[appeal decision edit evidence moderation pending removed report report_note revision warning], counts.keys
    assert_equal 0o600, reviewed.stat.mode & 0o777
    refute_includes reviewed.read, "never-transfer"
    assert_raises(Errno::EEXIST) { BoardMove::HistoryReview.write(dir, reviewed) }
    assert_raises(BoardTransfer::Invalid) { BoardMove::HistoryReview.write(dir, dir.join("bad")) }
    assert_no_difference %w[Report.count ReportAppeal.count Sanction.count PostRevision.count PostReview.count
      Alert.count ModerationEvent.count] do
      import(dir)
    end
    histories = ImportedHistory.where(source: "first")
    assert_equal counts, histories.group(:kind).count
    assert_equal "Private concern", histories.where(kind: "report").sole.fields.fetch("details")
    assert_equal "Please reconsider", histories.where(kind: "appeal").sole.fields.fetch("statement")
    assert_equal "Private sanction", histories.where(kind: "warning").sole.fields.fetch("reason")
    assert_equal "Hidden edit reason", histories.where(kind: "edit").sole.fields.fetch("reason")
    assert_equal "Hidden reply", histories.where(kind: "removed").sole.fields.fetch("body")
    assert_includes histories.where(kind: "pending").sole.fields.fetch("payload"), "Unpublished note"
    previous = histories.where(kind: "revision").sole
    refute_includes previous.payload_before_type_cast, "Original"
    assert_equal @post.id, previous.transfer.fetch("original").fetch("post")
    assert_not_equal @post.id, previous.post_id
    assert_equal "Public revision", Post.find(previous.post_id).body
    assert_equal previous.member_id, Post.find(previous.post_id).member_id
    assert_equal @report.evidence.expires_at.to_i, histories.where(kind: "evidence").sole.expires_at.to_i
    assert_equal 1, Post.removed.count
    second = export("second")
    rows = []
    BoardMove::Package.new(second).each { |r| rows << r["record"] if r["type"] == "history" }
    assert_equal [previous.transfer], rows.select { |r| r["origin"] == previous.origin && r["kind"] == "revision" }
    refute_match(/Original|Confidential review|Staff correction|Unpublished note/, bytes(second))
  end

  test "only the verified author can read their previous text while the forum remains accessible" do
    import(export("first"))
    version = ImportedHistory.where(kind: "revision").sole
    moved = Post.find(version.post_id)
    member = claim(moved.member)
    forum = moved.topic.forum
    forum.update!(access_mode: "public")
    get topic_path(moved.topic)
    refute_includes response.body, "Original"
    sign_in(@owner)
    get history_post_path(moved)
    assert_response :forbidden
    delete session_path
    self.post session_path, params: { email: member.name, password: "correct horse battery staple" }
    get history_post_path(moved)
    assert_response :success
    assert_includes response.body, "Original &lt;script&gt;old()&lt;/script&gt;"
    refute_match(/Staff correction|Confidential review|Unpublished note|No previous versions/, response.body)
    self.post personal_export_path, params: { previous_text: "1", current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      data = zip.read("data.jsonl")
      previous = data.lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "imported_previous_text" }.sole
      assert_equal [moved.id, "Original <script>old()</script>"], previous.values_at("post_id", "body")
      refute_match(/Staff correction|Confidential review|Unpublished note|Private concern/, data)
    end
    forum.update!(access_mode: "staff")
    get history_post_path(moved)
    assert_response :not_found
    assert_empty ImportedHistory.versions_for(moved, member)
    assert_difference "ImportedHistory.where(kind: 'pending').count", -1 do
      AccountClosure.reapply!(member, confirmation: member.name)
    end
    assert_difference "ImportedHistory.where(kind: 'revision').count", -1 do
      moved.destroy!
    end
    assert_equal 1, ImportedHistory.where(kind: "report").count
  end

  test "approval includes retention decisions and staged import respects expiry" do
    dir = export("first")
    trial = rehearse(dir)
    travel_to @report.evidence.expires_at + 1.second do
      assert_no_difference %w[Post.count Member.count ImportedHistory.count] do
        assert_raises(BoardTransfer::Invalid) { BoardMove::Import.new(dir, source: "first").run(apply: trial.approval) }
        assert_raises(BoardTransfer::Invalid) { BoardMove::StagedImport.new(dir, source: "first").resume!(apply: trial.approval) }
      end
      new_trial = rehearse(dir)
      assert_not_equal trial.approval, new_trial.approval
      assert_includes new_trial.issues.pluck("reason"), "historical evidence expired before import"
      BoardMove::StagedImport.new(dir, source: "first").resume!(apply: new_trial.approval)
      assert_empty ImportedHistory.where(kind: "evidence")
      assert_equal 1, ImportedHistory.where(kind: "report").count
      refute BoardMove::HistoryReview.write(dir, @scratch.join("filtered")).key?("evidence")
    end
  end

  test "conflicting revision attribution keeps both references without giving either member the text" do
    dir = export("first")
    import(dir)
    moved = Post.find(ImportedHistory.where(kind: "revision").sole.post_id)
    subject_id = ImportReference.find_by!(source: "first", kind: "author", original_id: @reporter.id).local_id
    original = BoardMove::HistoryRecord.build({
      "table" => "post_revisions", "id" => 5, "kind" => "revision", "time" => Time.current.to_i,
      "member" => @reporter.id, "post" => @post.id, "data" => { "body" => "Unconfirmed text", "markup" => "plain" }
    }, engine: "rubyboard", origin: SecureRandom.hex(16))
    warnings = []
    BoardMove::HistoryImport.new("first").add(original, issues: warnings)
    assert_equal ["unconfirmed revision author, held privately"], warnings.pluck("reason")
    archived = ImportedHistory.find_by!(origin: original.fetch("origin"))
    assert_equal [subject_id, moved.id], archived.transfer.values_at("member", "post")
    assert_equal original.fetch("original"), archived.transfer.fetch("original")
    moved.topic.forum.update!(access_mode: "public")
    [claim(moved.member), claim(Member.find(subject_id))].each do |member|
      refute ImportedHistory.author_versions(member).exists?(id: archived.id)
      refute ImportedHistory.versions_for(moved, member).exists?(id: archived.id)
      self.post session_path, params: { email: member.name, password: "correct horse battery staple" }
      get history_post_path(moved)
      assert_response(member.id == moved.member_id ? :success : :forbidden)
      refute_includes response.body, "Unconfirmed text"
      self.post personal_export_path, params: { previous_text: "1", current_password: "correct horse battery staple" }
      assert_response :success
      Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
        refute_includes zip.read("data.jsonl"), "Unconfirmed text"
        refute_includes zip.read("My writing.txt"), "Unconfirmed text"
      end
      delete session_path
    end
    exported = export("second")
    returned = []
    BoardMove::Package.new(exported).each do |section|
      returned << section["record"] if section.dig("record", "origin") == archived.origin
    end
    assert_equal [archived.transfer], returned
    comparison = BoardMove::HistoryComparison.compare(dir, exported)
    assert comparison[:ok]
    assert_equal 0, comparison[:missing_links]
    assert_operator comparison[:added], :>, 0
  end

  test "reusing an archive with a different source cannot duplicate its private history" do
    dir = export("first")
    import(dir)
    assert_no_difference %w[Member.count ImportedHistory.count Post.count] do
      error = assert_raises(BoardTransfer::Invalid) { BoardMove::Import.new(dir, source: "another").run }
      assert_match(/already imported/, error.message)
    end
  end

  test "expired evidence disappears from exports and can be purged independently of reports" do
    import(export("first"))
    travel_to @report.evidence.expires_at + 1.second do
      assert_empty ImportedHistory.available.where(kind: "evidence")
      assert_equal 1, ImportedHistory.purge_expired!
      assert_equal 1, ImportedHistory.where(kind: "report").count
      assert_equal 0, ImportedHistory.purge_expired!
    end
  end

  test "no-key exports warn and missing, loose or incorrect keys fail closed" do
    protected_dir = export("first")
    ENV.delete("HISTORY_KEY_FILE")
    assert_raises(BoardTransfer::Invalid) { rehearse(protected_dir) }
    ordinary = export("ordinary")
    assert_includes bytes(ordinary), "1 revision records omitted"
    assert_includes bytes(ordinary), "HISTORY_KEY_FILE"
    refute_match(/Unpublished note|Staff correction|Original|Hidden reply|Confidential review/, bytes(ordinary))
    wrong = @scratch.join("wrong")
    BoardMove::HistoryCipher.generate(wrong)
    ENV["HISTORY_KEY_FILE"] = wrong.to_s
    assert_raises(BoardTransfer::Invalid) { rehearse(protected_dir) }
    ENV["HISTORY_KEY_FILE"] = @key.to_s
    @key.chmod(0o644)
    assert_raises(BoardTransfer::Invalid) { rehearse(protected_dir) }
    @key.chmod(0o600)
    assert_raises(BoardTransfer::Invalid) { BoardMove::HistoryCipher.load!(@key, outside: [@scratch]) }
    assert_raises(Errno::EEXIST) { BoardMove::HistoryCipher.generate(@key) }
  end

  test "changed author mapping and reordered history fail even with a recomputed unkeyed checksum" do
    %w[mapping order].each do |change|
      dir = export(change)
      file = dir.join("records.jsonl")
      lines = file.readlines
      if change == "mapping"
        position = lines.index { |line| line.include?('"name":"Writer"') }
        lines[position] = lines[position].sub("Writer", "AnotherName")
      else
        a, b = lines.each_index.select { |i| lines[i].include?('"type":"history"') }.first(2)
        lines[a], lines[b] = lines[b], lines[a]
      end
      lines[-1] = JSON.generate(sha256: Digest::SHA256.hexdigest(lines[0...-1].join)) + "\n"
      file.write(lines.join)
      assert_no_difference %w[Member.count ImportedHistory.count] do
        assert_raises(BoardTransfer::Invalid) { rehearse(dir) }
      end
    end
  end

  test "private native metadata must identify the same member in both layers" do
    %w[profile_archive private_preference].each do |kind|
      data = { "owner" => "c" * 64, "original" => JSON.generate("member" => 17) }
      data.merge!(kind == "profile_archive" ? { "baseline" => nil } : { "author" => nil, "target" => nil })
      row = { "kind" => kind, "table" => kind, "id" => 5, "time" => 1_590_000_000, "member" => 17, "data" => data }
      check = ->(record) { BoardMove::HistoryRecord.build(record, engine: "smf21", origin: "c" * 32) }
      assert_equal 17, check.call(row).fetch("member")
      assert_raises(BoardMove::Invalid) { check.call(row.merge("member" => 18)) }
      assert_raises(BoardMove::Invalid) { check.call(row.merge("topic" => 11)) }
      [{ "original" => "{" }, { "owner" => nil }, { "extra" => 1 }, { "original" => "[]" }].each do |invalid|
        assert_raises(BoardMove::Invalid) { check.call(row.merge("data" => data.merge(invalid))) }
      end
    end
  end

  test "a deleted RubyBoard reply keeps its document, photograph and separately authorised original in private history" do
    before = ENV.to_h.slice("PRESERVE_IMAGE_ORIGINALS", "PRESERVE_HIDDEN_FILES", "PRESERVE_POST_FILES")
    ENV.delete("PRESERVE_POST_FILES")
    ENV.delete("PRESERVE_HIDDEN_FILES")
    ENV.delete("PRESERVE_IMAGE_ORIGINALS")
    post = @topic.posts.create!(member: @author, body: "Hidden photo caption")
    doc_info = { "filename" => "original-document.txt", "uploaded" => 0 }
    image_info = { "filename" => "original-photo.jpg", "comment" => "Private caption" }
    doc = PostAttachment.hold!(post, "unpublished.txt", "a private file", source_file: doc_info)
    photo = PostImage.create!(post: post, member: @author, alt_text: "unpublished alt", jpeg: "local JPEG", source_file: image_info)
    original = ImportedImageOriginal.store!(photo, "original with metadata")
    post.update_column(:removed_at, Time.current)
    assert_nil original.bytes_for(photo)

    ordinary = export("no-files")
    assert_includes bytes(ordinary), "2 files on removed posts omitted"
    read_headers = lambda do |path|
      review = @scratch.join("#{path.basename}.jsonl")
      BoardMove::HistoryReview.write(path, review)
      review.readlines.map { |line| JSON.parse(line) }.select { |row| row["kind"] == "hidden_file_head" }
    end
    assert_empty read_headers.call(ordinary)
    ENV["PRESERVE_HIDDEN_FILES"] = "yes"
    partial = export("no-originals")
    partial_headers = read_headers.call(partial)
    assert_equal %w[post_attachments post_images], partial_headers.map { |h| h.dig("data", "source_table") }
    assert partial_headers.none? { |h| h.fetch("data").key?("source_file") }
    ENV["PRESERVE_POST_FILES"] = "yes"
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    path = export("removed-files")
    refute_match(/unpublished|private file|with metadata|Hidden photo caption|local JPEG/, bytes(path))
    assert_equal %w[discussions.jsonl records.jsonl], path.children.map { |file| file.basename.to_s }.sort
    headers = read_headers.call(path)
    assert_equal 3, headers.size
    refute_match(/original-document|original-photo|Private caption/, bytes(path))
    original_details = headers.map { |h| BoardMove::HiddenFile.source_file(h.fetch("data")) }
    assert_equal [doc_info, image_info, nil], original_details
    [doc, photo, original].zip(headers, ["a private file", "local JPEG", "original with metadata"]).each do |source, row, expected|
      assert_equal post.id, row.dig("data", "parent_id")
      assert_equal source.class.table_name, row.dig("data", "source_table")
      assert_equal source.id, row.dig("data", "source_id")
      assert_equal "unpublished alt", row.dig("data", "alt") unless source == doc
      output = @scratch.join("verified-#{row["id"]}.bin")
      BoardMove::HiddenFileSelection.new("#{row["origin"]}:#{row["id"]}").extract(path, output)
      assert_equal expected, output.binread
    end
    assert_no_difference %w[PostAttachment.count PostImage.count ImportedImageOriginal.count] do
      import(path)
    end
    assert_equal 3, ImportedHistory.where(kind: "hidden_file_head").count
    returned = read_headers.call(export("returned-files")).select { |row| row["origin"] == headers.first["origin"] }
    assert_equal 3, returned.size
    assert_equal original_details, returned.map { |h| BoardMove::HiddenFile.source_file(h.fetch("data")) }
    photo.update_column(:jpeg, "a different JPEG")
    changed = export("changed")
    assert_equal 2, read_headers.call(changed).count { |row| row["origin"] != headers.first["origin"] }
    assert_includes bytes(changed), "Original image on removed post no longer matches"
    ENV.delete("HISTORY_KEY_FILE")
    assert_raises(BoardMove::Invalid) { export("missing-key") }
  ensure
    %w[PRESERVE_IMAGE_ORIGINALS PRESERVE_HIDDEN_FILES PRESERVE_POST_FILES].each { |name| ENV[name] = before[name] }
  end

  private

  def export(name)
    dir = @scratch.join(name)
    dir.mkdir(0o700)
    BoardMove::Export.run(dir)
    dir
  end

  def claim(member)
    code = ArchiveIdentity.find_by!(member: member).issue!(@owner, "correct horse battery staple")
    ArchiveIdentity.claim!(code, "correct horse battery staple", "correct horse battery staple")
  end

  def bytes(directory)
    directory.join("discussions.jsonl").read + directory.join("records.jsonl").read
  end

  def rehearse(dir)
    job = BoardMove::Import.new(dir, source: "first")
    job.run
    job
  end

  def import(dir)
    trial = nil
    assert_no_difference %w[Member.count ImportedHistory.count] do
      trial = rehearse(dir)
    end
    BoardMove::Import.new(dir, source: "first").run(apply: trial.approval)
  end
end
