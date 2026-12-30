require "test_helper"

class MailFilesTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @sent = 2.days.ago.to_i
    @file_time = (@sent - 60)
    @document = "Synthetic field notes\x00\xff".b
    @held = "Held fixture".b
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "mail files map to expanded envelopes, are always held, and re-export exact bytes and metadata" do
    path = write_package("source")
    trial = importer(path)
    assert_no_difference ["ImportedMessage.count", "ImportedMailFile.count", "ImportReference.count"] do
      trial.run
    end
    assert_empty trial.issues
    assert_no_difference ["Alert.count", "AlertMail.count"] do
      importer(path).run(apply: trial.approval)
    end

    letter = ImportedMessage.find(mapped("club", "mail_item", 81))
    direct = PrivateMessage.find(mapped("club", "message", 81))
    assert_equal "Retained envelope", letter.body
    assert_equal "Separate ordinary message", direct.body
    file = ImportedMailFile.find(mapped("club", "mail_file", 501))
    held = ImportedMailFile.find(mapped("club", "mail_file", 502))
    assert_equal [file.id, held.id].sort, letter.mail_files.ids.sort
    assert_empty letter.mail_files.released
    assert_equal ["Field notes.txt", "Original file comment", @file_time], [file.name, file.comment, file.created_at.to_i]
    assert_equal [@document.bytesize, Digest::SHA256.hexdigest(@document)], [file.byte_size, file.sha256]
    assert_equal @document, file.verified_bytes
    assert_equal @held, held.verified_bytes
    assert_nil held.comment
    assert_no_match(/Synthetic field notes|Original file comment/, file.attributes_before_type_cast.values.join(" "))

    file.update!(released_at: Time.current)
    exported = directory("returned")
    assert_equal 2, BoardMove::Export.run(exported).fetch("mail_file")
    package = BoardMove::Package.new(exported)
    files = []
    package.each { |row| files << row if row["type"] == "mail_file" }
    returned = files.find { |row| row["id"] == file.id }
    assert_equal letter.id, returned.fetch("mail")
    assert_equal ["Field notes.txt", "Original file comment", @file_time, true], returned.values_at("name", "comment", "time", "released")
    assert_equal @document, package.bytes(returned)
    other = files.find { |row| row["id"] == held.id }
    assert_equal [letter.id, false], other.values_at("mail", "released")
    assert_equal @held, package.bytes(other)

    trial2 = importer(exported, "second")
    trial2.run
    importer(exported, "second").run(apply: trial2.approval)
    returned_letter = ImportedMessage.find(mapped("second", "mail_item", letter.id))
    assert_not_equal letter.id, returned_letter.id
    copy = ImportedMailFile.find(mapped("second", "mail_file", file.id))
    assert_equal returned_letter.id, copy.imported_message_id
    assert_equal [@document, file.name, file.comment, @file_time], [copy.verified_bytes, copy.name, copy.comment, copy.created_at.to_i]
    assert_nil copy.released_at
    assert_equal letter.expires_at.to_i, returned_letter.expires_at.to_i
  end

  test "retention excludes linked mail files but their bytes are still checked in ordinary and staged moves" do
    @sent = 181.days.ago.to_i
    @file_time = @sent - 60
    path = write_package("expired")
    trial = importer(path)
    trial.run
    assert_equal 2, trial.issues.count { |issue| issue["kind"] == "mail_file" && issue["reason"].include?("retention") }
    importer(path).run(apply: trial.approval)
    assert_empty ImportedMessage.all
    assert_empty ImportedMailFile.all
    assert_empty ImportReference.where(kind: "mail_file")
    assert_not BoardMove::Export.run(directory("no-expired-mail"))["mail_file"].positive?

    path = write_package("expired-damaged")
    review = importer(path, "damaged")
    review.run
    path.join(Digest::SHA256.hexdigest(@document)).binwrite("Corrupted held bytes")
    assert_no_difference ["Member.count", "Post.count", "ImportedMailFile.count", "ImportReference.count", "MoveCheckpoint.count"] do
      assert_raises(BoardMove::Invalid) { importer(path, "damaged").run(apply: review.approval) }
      assert_raises(BoardMove::Invalid) do
        BoardMove::StagedImport.new(path, source: "damaged").resume!(apply: review.approval)
      end
    end
  end

  test "unavailable mail parent and duplicate file IDs fail atomically" do
    orphan = write_package("orphan", envelope: false)
    duplicate = write_package("duplicate", duplicate: true)
    [orphan, duplicate].each do |path|
      assert_no_difference ["Member.count", "PrivateMessage.count", "ImportedMessage.count", "ImportedMailFile.count", "ImportReference.count", "MoveReceipt.count"] do
        assert_raises(BoardMove::Invalid) { importer(path).run }
      end
    end
  end

  test "staged resume places each file only once and keeps the release flag private" do
    path = write_package("staged")
    trial = importer(path)
    trial.run
    assert_raises(Interrupt) do
      BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1) { raise Interrupt }
    end
    assert_empty ImportedMailFile.all
    assert_empty ImportedMessage.all
    assert MoveCheckpoint.exists?(source: "club")
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_empty MoveCheckpoint.all
    assert_equal 2, ImportedMailFile.count
    assert_equal 2, ImportReference.where(kind: "mail_file", source: "club").count
    assert_empty ImportedMailFile.released
    assert_raises(BoardMove::Invalid) { BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval) }
    assert_equal 2, ImportedMailFile.count
  end

  test "expired letters are absent from export and corrupt retained bytes prevent a complete export even while held" do
    path = write_package("source")
    trial = importer(path)
    trial.run
    importer(path).run(apply: trial.approval)
    file = ImportedMailFile.find(mapped("club", "mail_file", 501))
    ImportedMailFile.where(id: file.id).update_all(encoded_data: "invalid!")
    assert_raises(ImportedMailFile::Invalid) { BoardMove::Export.run(directory("damaged-return")) }
    travel 181.days do
      exported = directory("expired-return")
      counts = BoardMove::Export.run(exported)
      assert_equal 0, counts["mail_item"]
      assert_equal 0, counts["mail_file"]
      assert_not exported.join(Digest::SHA256.hexdigest(@document)).exist?
      ImportedMessage.purge_expired!(Time.current)
      assert_empty ImportedMailFile.all
    end
  end

  test "file export lookups scale with actual files rather than empty envelopes" do
    path = write_package("source")
    trial = importer(path)
    trial.run
    importer(path).run(apply: trial.approval)
    letter = ImportedMessage.sole
    recipient = letter.recipients.sole.member
    60.times do
      extra = ImportedMessage.create!(sender: letter.sender, sent_copy: true, body: "Synthetic unrelated mail", expires_at: 20.days.from_now)
      extra.recipients.create!(member: recipient, kept: true, blind: false, opened: true)
    end
    queries = []
    capture = ->(*args) do
      sql = args.last.fetch(:sql)
      queries << sql if sql.include?('FROM "imported_mail_files"') && sql.include?("WHERE")
    end
    output = directory("batch-return")
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      counts = BoardMove::Export.run(output)
      assert_equal 61, counts.fetch("mail_item")
      assert_equal 2, counts.fetch("mail_file")
    end
    # One integrity check, two file reads and at most one final empty read.
    assert_operator queries.size, :<=, 4
    assert queries.all? { |sql| sql.include?("LIMIT") }, "File export fetched an unbounded set of encrypted payloads"
  end

  test "long valid metadata survives exactly and corrupt stored metadata cannot become a package" do
    name = "n" * 1020 + ".txt"
    comment = "é" * 32_767 + "x"
    path = write_package("long", filename: name, comment: comment)
    trial = importer(path)
    trial.run
    importer(path).run(apply: trial.approval)
    file = ImportedMailFile.find(mapped("club", "mail_file", 501))
    assert_equal [name, comment], [file.name, file.comment]
    returned = directory("long-return")
    BoardMove::Export.run(returned)
    record = nil
    BoardMove::Package.new(returned).each { |row| record = row if row["type"] == "mail_file" && row["id"] == file.id }
    assert_equal [name, comment], record.values_at("name", "comment")

    too_long = write_package("oversize-metadata", comment: comment + "x")
    assert_no_difference ["ImportedMessage.count", "ImportedMailFile.count", "ImportReference.count"] do
      assert_raises(BoardMove::Invalid) { importer(too_long, "oversize").run }
    end
    ImportedMailFile.where(id: file.id).update_all(name: "../unexpected.txt")
    assert_raises(ImportedMailFile::Invalid) { BoardMove::Export.run(directory("unsafe-stored-name")) }
  end

  private

  def importer(path, source = "club") = BoardMove::Import.new(path, source: source)
  def mapped(source, kind, id) = ImportReference.find_by!(source: source, kind: kind, original_id: id).local_id
  def directory(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def write_package(name, envelope: true, duplicate: false, filename: "Field notes.txt", comment: "Original file comment")
    path = directory(name)
    package = BoardMove::Package.new(path)
    package.write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "phpbb33")
        records.add("forum", id: 1, name: "Fixture forum")
        records.add("topic", id: 1, title: "Synthetic topic", pinned: false, locked: false)
        records.add("post", id: 1, author: 1, name: "Alice", time: @sent, body: "Synthetic post")
        records.finish
      end
      out.add("section", id: 1, name: "Fixture section", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob].each_with_index do |member, index|
        out.add("member", id: index + 1, name: member, time: @sent, signature: "", status: "active")
      end
      # Source file ordering is deliberately independent of the envelope.
      out.image("mail_file", @document, id: 501, mail: 81, name: filename, comment: comment, time: @file_time, released: true)
      out.add("message", id: 81, sender: 1, recipient: 2, time: @sent, body: "Separate ordinary message", read: true)
      if envelope
        out.add("mail_item", id: 81, sender: 1, sent: true, recipients: [{ "member" => 2, "blind" => false, "kept" => true, "read" => true }],
          time: @sent, subject: "Fixture envelope", body: "Retained envelope")
      end
      out.image("mail_file", @held, id: duplicate ? 501 : 502, mail: 81, name: "Held.bin", released: false)
    end
    path
  end
end
