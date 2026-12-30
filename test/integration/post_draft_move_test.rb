require "test_helper"

class PostDraftMoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @date = 3.days.ago.to_i
    @file_time = @date - 60
    @bytes = "Synthetic private draft file\x00\xff".b
    @other_bytes = "Other unpublished file".b
    @draft = { id: 11, member: 2, forum: 1, topic: 11, time: @date, subject: "Unsent reply",
      body: "Private unsent café\n[b]Thursday[/b]", markup: "bbcode", expires_at: 4.days.from_now.to_i }
    @second = @draft.merge(id: 12, subject: "S" * 180, body: "Long unsent text " * 1000, markup: "markdown")
    @new_topic = @draft.merge(id: 13, forum: 2, topic: 0, subject: "", body: "", markup: "plain", expires_at: nil,
      question: "Draft poll question", options: "Choice A\nChoice B", days: "5")
    @file = { id: 11, draft: 11, name: "Research notes café.txt", released: true, time: @file_time }
    @other_file = { id: 12, draft: 13, name: "Another draft.dat", released: false, time: @date }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "private package preserves duplicate destinations, unfinished writing, and held files across a return trip" do
    path = write_package("source", drafts: [@draft, @second, @new_topic], files: [[@file, @bytes], [@other_file, @other_bytes]])
    trial = importer(path)
    assert_no_difference ["Draft.count", "DraftFile.count", "ImportReference.count", "MoveReceipt.count"] do
      trial.run
    end
    assert_empty trial.issues
    assert_no_difference ["Alert.count", "AlertMail.count", "PostAttachment.count", "Poll.count"] do
      importer(path).run(apply: trial.approval)
    end

    reply = Draft.find(mapped("club", "draft", 11))
    second = Draft.find(mapped("club", "draft", 12))
    new_topic = Draft.find(mapped("club", "draft", 13))
    assert_equal 3, Draft.originals.count
    assert_empty Draft.working
    assert_equal "Bob", reply.member.name
    assert_equal ["Topic", mapped("club", "topic", 11)], [reply.destination_type, reply.destination_id]
    assert_equal reply.destination, second.destination
    assert_equal [@draft[:subject], @draft[:body], @draft[:markup], @date], [reply.subject, reply.body, reply.markup, reply.updated_at.to_i]
    assert_equal [@second[:subject], @second[:body], "markdown"], [second.subject, second.body, second.markup]
    assert_equal ["Forum", mapped("club", "forum", 2)], [new_topic.destination_type, new_topic.destination_id]
    assert_equal ["", "", "Draft poll question", "Choice A\nChoice B", "5"],
      [new_topic.subject, new_topic.body, new_topic.poll_question, new_topic.poll_options, new_topic.poll_days]
    assert_equal @draft[:expires_at], reply.expires_at.to_i
    assert_nil new_topic.expires_at
    assert_equal ["Published discussion one", "Published discussion two"], Post.order(:id).pluck(:body)
    assert_no_match(/Private unsent café|Unsent reply/, reply.attributes_before_type_cast.values.join(" "))
    assert_no_match(/Draft poll question|Choice A/, new_topic.attributes_before_type_cast.values.join(" "))

    file = DraftFile.find(mapped("club", "draft_file", 11))
    other_file = DraftFile.find(mapped("club", "draft_file", 12))
    assert_equal reply.id, file.draft_id
    assert_equal new_topic.id, other_file.draft_id
    assert_equal [@file[:name], @file_time, @bytes.bytesize, Digest::SHA256.hexdigest(@bytes), @bytes],
      [file.name, file.created_at.to_i, file.byte_size, file.sha256, file.verified_bytes]
    assert_equal @other_bytes, other_file.verified_bytes
    assert_empty DraftFile.released
    assert_no_match(/Research notes|Synthetic private draft file/, file.attributes_before_type_cast.values.join(" "))
    assert_not_includes file.read_attribute_before_type_cast(:encoded_data), Base64.strict_encode64(@bytes)

    # Even when the destination's discussions are public, the corresponding
    # unsent writing and original files stay outside the discussion stream.
    public_forum = reply.destination.forum
    public_forum.update!(access_mode: "public")
    public_export = @root.join("public.jsonl")
    BoardTransfer::Export.run(public_export, ids: [public_forum.id])
    assert_includes public_export.read, "Published discussion one"
    assert_not_includes public_export.read, "Private unsent"
    assert_not_includes public_export.read, "Research notes"
    assert_not_includes public_export.read, file.sha256

    file.update!(released_at: Time.current)
    returned = directory("returned")
    counts = BoardMove::Export.run(returned)
    assert_equal 3, counts["draft"]
    assert_equal 2, counts["draft_file"]
    package = BoardMove::Package.new(returned)
    records = draft_records(package)
    assert_not_includes package.discussions.read, "Private unsent"
    assert_not_includes package.discussions.read, "Draft poll question"
    assert_equal [reply.member_id, reply.destination_id, public_forum.id, @draft[:body], @draft[:expires_at]],
      records.fetch(["draft", reply.id]).values_at("member", "topic", "forum", "body", "expires_at")
    returned_file = records.fetch(["draft_file", file.id])
    assert_equal [reply.id, @file[:name], @file_time, true], returned_file.values_at("draft", "name", "time", "released")
    assert_equal @bytes, package.bytes(returned_file)
    assert_equal [new_topic.id, false], records.fetch(["draft_file", other_file.id]).values_at("draft", "released")

    second_trial = importer(returned, "back")
    second_trial.run
    importer(returned, "back").run(apply: second_trial.approval)
    restored_reply = Draft.find(mapped("back", "draft", reply.id))
    restored_file = DraftFile.find(mapped("back", "draft_file", file.id))
    assert_not_equal reply.member_id, restored_reply.member_id
    assert_not_equal reply.destination_id, restored_reply.destination_id
    assert_equal [reply.body, reply.expires_at], [restored_reply.body, restored_reply.expires_at]
    assert_equal restored_reply.id, restored_file.draft_id
    assert_equal [@bytes, @file_time, @file[:name]], [restored_file.verified_bytes, restored_file.created_at.to_i, restored_file.name]
    assert_nil restored_file.released_at

    travel 5.days do
      expired_counts = BoardMove::Export.run(directory("after-expiry"))
      assert_equal 2, expired_counts["draft"] # Both indefinite poll drafts survive.
      assert_equal 2, expired_counts["draft_file"]
      assert_difference "Draft.count", -4 do
        assert_difference "DraftFile.count", -2 do
          PrivateMessage.purge_expired!
        end
      end
    end
  end

  test "SMF composer flags survive an encrypted RubyBoard draft return without activating moderator intent" do
    presentation = { "smileys_enabled" => 0, "icon" => "thumbup", "locked" => 1, "is_sticky" => 1 }
    path = write_package("smf-presentation", drafts: [@draft.merge(smf_presentation: presentation)], files: [], engine: "smf21")
    trial = importer(path)
    trial.run
    importer(path).run(apply: trial.approval)
    original = Draft.originals.sole
    assert_equal presentation, original.smf_presentation
    ciphertext = Draft.connection.select_value("SELECT smf_presentation FROM drafts WHERE id=#{original.id}")
    refute_includes ciphertext, "thumbup"
    refute_includes ciphertext, "smileys_enabled"
    assert_empty Draft.working
    refute original.destination.locked?
    refute original.destination.pinned?
    working = Draft.new(member: original.member, destination: original.destination, subject: original.subject, body: original.body,
      version: SecureRandom.hex(16), submission_key: SecureRandom.uuid, smf_presentation: presentation)
    refute working.valid?
    assert_includes working.errors.attribute_names, :smf_presentation

    returned = directory("smf-return")
    BoardMove::Export.run(returned)
    records = draft_records(BoardMove::Package.new(returned))
    assert_equal presentation, records.values.find { |row| row["type"] == "draft" }.fetch("smf_presentation")
    comparison = BoardMove::ContentComparison.compare(path, returned)
    assert_equal({ matched: 1, missing: 0, added: 0 }, comparison.fetch(:comparisons).fetch("draft_presentation"))
    second = importer(returned, "another")
    second.run
    importer(returned, "another").run(apply: second.approval)
    assert_equal [presentation, presentation], Draft.originals.order(:id).map(&:smf_presentation)
  end

  test "expired and future drafts exclude their files and invalidate the rehearsal when a cutoff passes" do
    drafts = [@draft.merge(expires_at: 1.minute.from_now.to_i),
      @draft.merge(id: 12, expires_at: 1.hour.ago.to_i), @draft.merge(id: 13, time: 1.day.from_now.to_i, expires_at: nil)]
    files = drafts.map { |draft| [@file.merge(id: draft[:id], draft: draft[:id]), @bytes] }
    path = write_package("deadline", drafts: drafts, files: files)
    trial = importer(path)
    trial.run
    assert_equal 2, trial.issues.count { |issue| issue["kind"] == "draft" }
    assert_equal 2, trial.issues.count { |issue| issue["kind"] == "draft_file" }
    assert_equal({ "received" => 3, "retained" => 1, "held" => 1, "skipped" => 2 }, trial.outcomes.fetch("draft_file"))
    assert_equal({ "received" => 3, "retained" => 1, "held" => 0, "skipped" => 2 }, trial.outcomes.fetch("draft"))
    travel 2.minutes do
      assert_no_difference %w[Member.count Draft.count DraftFile.count ImportReference.count MoveReceipt.count MoveCheckpoint.count] do
        assert_raises(BoardMove::Invalid) { importer(path).run(apply: trial.approval) }
        assert_raises(BoardMove::Invalid) { BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval) }
      end
      fresh = importer(path)
      fresh.run
      assert_equal 3, fresh.issues.count { |issue| issue["kind"] == "draft" }
      assert_equal 3, fresh.issues.count { |issue| issue["kind"] == "draft_file" }
      importer(path).run(apply: fresh.approval)
      assert_equal fresh.outcomes, MoveReceipt.sole.outcomes
      assert_equal 3, MoveReceipt.sole.outcomes.dig("draft_file", "skipped")
      assert_empty Draft.all
      assert_empty DraftFile.all
      assert_empty ImportReference.where(kind: %w[draft draft_file])
    end
  end

  test "invalid draft fields, ownership, forum pairing and duplicate original identifiers roll back" do
    invalid = [@draft.merge(member: 99), @draft.merge(member: 3), @draft.merge(forum: 99), @draft.merge(forum: 2),
      @draft.merge(topic: 99), @draft.merge(topic: "11"), @draft.merge(id: 0), @draft.merge(time: -1),
      @draft.merge(time: 2**32), @draft.merge(expires_at: @date), @draft.merge(markup: "html"),
      @draft.merge(body: "x" * 500_001), @draft.merge(subject: "x" * 4097), @draft.merge(body: "bad\0"),
      @draft.merge(question: "x" * 161), @draft.merge(options: "x" * 1201), @draft.merge(days: "100"),
      @draft.merge(smf_presentation: {}), @draft.merge(smf_presentation: { "locked" => true }),
      @draft.merge(smf_presentation: { "is_sticky" => 256 }), @draft.merge(smf_presentation: { "icon" => "x" * 17 }),
      @draft.merge(smf_presentation: { "smileys_enabled" => "0" }), @draft.merge(smf_presentation: { "unknown" => 1 })]
    invalid.each_with_index do |record, i|
      path = write_package("bad-draft#{i}", drafts: [record], files: [])
      assert_no_difference %w[Member.count Post.count Draft.count DraftFile.count ImportReference.count MoveReceipt.count] do
        assert_raises(BoardMove::Invalid) { importer(path).run }
      end
    end
    duplicate = write_package("duplicate-draft", drafts: [@draft, @draft], files: [])
    assert_raises(BoardMove::Invalid) { importer(duplicate).run }
    assert_empty Draft.all
    assert_empty Member.all
  end

  test "file identity cannot bind to a different record kind and invalid file fields fail atomically" do
    invalid = [@file.merge(draft: 12), @file.merge(id: 0), @file.merge(draft: 0), @file.merge(draft: "11"),
      @file.merge(time: -1), @file.merge(time: 2**32), @file.merge(name: "   "), @file.merge(name: "bad\0"),
      @file.merge(name: "x" * 1025), @file.merge(released: "true")]
    invalid.each_with_index do |record, i|
      path = write_package("bad-file#{i}", drafts: [@draft], files: [[record, @bytes]])
      assert_no_difference %w[Member.count Post.count Draft.count DraftFile.count ImportReference.count MoveReceipt.count] do
        assert_raises(BoardMove::Invalid) { importer(path).run }
      end
    end
    path = write_package("duplicate-file", drafts: [@draft, @new_topic],
      files: [[@file, @bytes], [@other_file.merge(id: @file[:id]), @other_bytes]])
    assert_raises(BoardMove::Invalid) { importer(path).run }
    assert_empty DraftFile.all

    # Post 11 and topic 11 both exist in this package; there is no draft 11.
    orphan = write_package("orphan-file", drafts: [@new_topic], files: [[@file, @bytes]])
    assert_raises(BoardMove::Invalid) { importer(orphan).run }
    assert_empty Draft.all
    assert_empty Member.all
  end

  test "even an expired draft file's package bytes must pass both normal and staged verification" do
    path = write_package("expired-corrupt", drafts: [@draft.merge(expires_at: 1.hour.ago.to_i)], files: [[@file, @bytes]])
    trial = importer(path)
    trial.run
    assert_equal 1, trial.issues.count { |issue| issue["kind"] == "draft_file" }
    path.join(Digest::SHA256.hexdigest(@bytes)).binwrite("Corrupted held bytes")
    assert_no_difference %w[Member.count Post.count Draft.count DraftFile.count ImportReference.count MoveReceipt.count MoveCheckpoint.count] do
      assert_raises(BoardMove::Invalid) { importer(path).run(apply: trial.approval) }
      assert_raises(BoardMove::Invalid) { BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval) }
    end
  end

  test "interrupted staged import creates each original and file once during finalization" do
    path = write_package("staged", drafts: [@draft, @second, @new_topic], files: [[@file, @bytes], [@other_file, @other_bytes]])
    trial = importer(path)
    trial.run
    staged = -> { BoardMove::StagedImport.new(path, source: "club") }
    assert_raises(Interrupt) { staged.call.resume!(apply: trial.approval, batch_size: 1) { raise Interrupt } }
    assert MoveCheckpoint.exists?(source: "club")
    assert_empty Draft.all
    assert_empty DraftFile.all
    staged.call.resume!(apply: trial.approval, batch_size: 1)
    assert_empty MoveCheckpoint.all
    assert_equal 3, Draft.originals.count
    assert_equal 2, DraftFile.count
    assert_equal 3, MoveReceipt.sole.outcomes.dig("draft", "retained")
    assert_equal 2, MoveReceipt.sole.outcomes.dig("draft_file", "held")
    assert_equal 3, ImportReference.where(source: "club", kind: "draft").count
    assert_equal 2, ImportReference.where(source: "club", kind: "draft_file").count
    assert_equal mapped("club", "draft", 11), DraftFile.find(mapped("club", "draft_file", 11)).draft_id
    assert_equal mapped("club", "draft", 13), DraftFile.find(mapped("club", "draft_file", 12)).draft_id
    assert_empty DraftFile.released
    assert_no_difference %w[Draft.count DraftFile.count ImportReference.count MoveReceipt.count] do
      assert_raises(BoardMove::Invalid) { staged.call.resume!(apply: trial.approval) }
    end
  end

  private

  def importer(path, source = "club") = BoardMove::Import.new(path, source: source)
  def mapped(source, kind, id) = ImportReference.find_by!(source: source, kind: kind, original_id: id).local_id
  def directory(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def draft_records(package)
    {}.tap do |records|
      package.each do |row|
        records[[row["type"], row["id"]]] = row if %w[draft draft_file].include?(row["type"])
      end
    end
  end

  def write_package(name, drafts:, files:, engine: "mybb18")
    path = directory(name)
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, engine)
        records.add("forum", id: 1, name: "Fixture forum one")
        records.add("topic", id: 11, title: "Synthetic topic one", pinned: false, locked: false)
        records.add("post", id: 11, author: 1, name: "Alice", time: @date, body: "Published discussion one")
        records.add("forum", id: 2, name: "Fixture forum two")
        records.add("topic", id: 12, title: "Synthetic topic two", pinned: false, locked: false)
        records.add("post", id: 12, author: 1, name: "Alice", time: @date, body: "Published discussion two")
        records.finish
      end
      # Files deliberately precede their parent drafts and owner records.
      files.each { |file, bytes| out.image("draft_file", bytes, **file) }
      drafts.each { |draft| out.add("draft", **draft) }
      out.add("section", id: 1, name: "Fixture section", position: 1)
      [1, 2].each { |id| out.add("branch", id: id, section: 1, parent: 0, position: id, description: "", access: "staff") }
      %w[Alice Bob Guest].each_with_index do |member, index|
        out.add("member", id: index + 1, name: member, time: @date, signature: "", status: member == "Guest" ? "guest" : "active")
      end
    end
    path
  end
end
