require "test_helper"

class ReturnedMailFilesTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @owner = create_member(name: "MainHost", role: "owner")
    @sent = 2.days.ago.to_i
    @deadline = 4.hours.from_now.to_i
    @bytes = "Synthetic field notes\x00\xff".b
    @sent_bytes = "Sender's retained copy".b
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "returned files stay held until independently reviewed and only surviving copies confer access" do
    path = package("returned")
    trial = importer(path, mode: "retained")
    assert_no_difference %w[Member.count ImportedMessage.count ImportedMailFile.count MoveReceipt.count] do
      trial.run
    end
    assert_empty trial.issues
    assert_no_difference %w[Alert.count AlertMail.count PrivateMessage.count] do
      importer(path, mode: "retained").run(apply: trial.approval)
    end
    assert_empty ActionMailer::Base.deliveries
    assert_equal 2, MoveReceipt.sole.retained("mail_item")
    assert_equal 2, MoveReceipt.sole.retained("mail_file")

    incoming, outgoing = [81, 82].map { |id| mapped("mail_item", id, ImportedMessage) }
    file, sent_file = [501, 502].map { |id| mapped("mail_file", id, ImportedMailFile) }
    assert_equal [@deadline, @deadline], [incoming, outgoing].map { |letter| letter.expires_at.to_i }
    assert_equal [false, true], [incoming, outgoing].map(&:sent_copy?)
    assert_equal [incoming.id, outgoing.id], [file, sent_file].map(&:imported_message_id)
    assert_empty ImportedMailFile.released
    assert_equal [@bytes, @sent_bytes], [file, sent_file].map(&:verified_bytes)
    assert_equal ["Field notes.txt", "Original private comment"], [file.name, file.comment]

    alice, bob, clare = [1, 2, 3].map { |id| claim(mapped("author", id, Member)) }
    url = imported_message_mail_file_path(incoming, file)
    sent_url = imported_message_mail_file_path(outgoing, sent_file)
    get url
    assert_redirected_to new_session_path
    enter(bob)
    get imported_message_path(incoming)
    assert_response :ok
    assert_select "a[download]", count: 0
    assert_not_includes response.body, "Field notes.txt"
    assert_not_includes response.body, "Original private comment"
    get url
    assert_response :not_found
    post personal_export_path, params: { current_password: "wrong password" }
    assert_response :unprocessable_content
    assert_no_private_files(download)

    review = BoardMove::MailFileReview.new("club")
    assert_no_difference %w[Alert.count AlertMail.count PrivateMessage.count] do
      [501, 502].each do |id|
        proposal = review.review(id, action: "release")
        assert_equal 1, proposal.fetch(:readers)
        assert review.review(id, action: "release", apply: proposal.fetch(:approval))[:released]
      end
    end
    get imported_message_path(incoming)
    assert_select "a[download][href=?] bdi", url, text: "Field notes.txt"
    assert_includes response.body, "Original private comment"
    get url
    assert_response :ok
    assert_equal "application/octet-stream", response.media_type
    assert_equal @bytes, response.body.b
    get sent_url
    assert_response :not_found
    assert_private_file(download, file, @bytes)
    delete session_path

    # A missing sender copy cannot be recovered through a matching header.
    # Alice may read her other surviving sent-only letter and its file.
    enter(alice)
    get imported_message_path(incoming)
    assert_response :not_found
    get url
    assert_response :not_found
    get sent_url
    assert_response :ok
    assert_equal @sent_bytes, response.body.b
    assert_private_file(download, sent_file, @sent_bytes)
    delete session_path

    # Clare was an explicit historical address, but neither copy survived.
    # Even the board owner has no access to these private attachments.
    [clare, @owner].each do |member|
      member == @owner ? sign_in(member) : enter(member)
      [incoming, outgoing].each do |letter|
        get imported_message_path(letter)
        assert_response :not_found
      end
      [url, sent_url].each do |link|
        get link
        assert_response :not_found
      end
      assert_no_private_files(download)
      delete session_path
    end

    # File rows and quota disappear with their parent. Reviews of a missing
    # parent must fail even when the import still has its original reference.
    proposal = review.review(502, action: "hold")
    outgoing.destroy!
    assert_not ImportedMailFile.exists?(sent_file.id)
    assert_equal @bytes.bytesize, MediaBudget.used
    assert_raises(BoardMove::Invalid) { review.review(502, action: "hold", apply: proposal.fetch(:approval)) }

    release = review.review(501, action: "hold")
    review.review(501, action: "hold", apply: release.fetch(:approval))
    stale = review.review(501, action: "release")
    travel_to(Time.at(@deadline + 1)) do
      assert_raises(BoardMove::Invalid) { review.review(501, action: "release", apply: stale.fetch(:approval)) }
      enter(bob)
      get url
      assert_response :not_found
      assert_no_private_files(download)
      assert_equal 1, ImportedMessage.purge_expired!(Time.current)
      assert_empty ImportedMailFile.all
      assert_equal 0, MediaBudget.used
    end
  end

  test "expired recovered deadlines omit both native letters and files in every requested history mode" do
    @deadline = 1.hour.ago.to_i
    path = package("expired")
    %w[recent retained].each do |mode|
      trial = importer(path, mode: mode, source: mode)
      trial.run
      assert_equal 2, trial.issues.count { |issue| issue["kind"] == "mail_item" && issue["reason"] == "past retention" }
      assert_equal 2, trial.issues.count { |issue| issue["kind"] == "mail_file" && issue["reason"].include?("retention") }
      assert_no_difference %w[ImportedMessage.count ImportedMailFile.count Alert.count AlertMail.count] do
        importer(path, mode: mode, source: mode).run(apply: trial.approval)
      end
      receipt = MoveReceipt.find_by!(source: mode)
      assert_equal [0, 0], %w[mail_item mail_file].map { |kind| receipt.retained(kind) }
      assert_empty ImportReference.where(source: mode, kind: %w[mail_item mail_file])
    end
  end

  test "recent mode can shorten a valid deadline but retained mode never extends it" do
    @sent = (180.days.ago + 1.hour).to_i
    @deadline = 2.days.from_now.to_i
    path = package("near-cutoff")
    %w[recent retained].each do |mode|
      trial = importer(path, mode: mode, source: mode)
      trial.run
      importer(path, mode: mode, source: mode).run(apply: trial.approval)
      expected = mode == "recent" ? @sent + PrivateMessage::RETENTION.to_i : @deadline
      assert_equal expected, mapped("mail_item", 81, ImportedMessage, source: mode).expires_at.to_i
      assert_nil mapped("mail_file", 501, ImportedMailFile, source: mode).released_at
    end
  end

  test "deadlines cannot precede the letter or extend the maximum reading window" do
    [@sent, (181.days.from_now).to_i].each_with_index do |deadline, i|
      @deadline = deadline
      path = package("bad-deadline-#{i}")
      %w[recent retained].each do |mode|
        assert_no_difference %w[Member.count ImportedMessage.count ImportedMailFile.count MoveReceipt.count ImportReference.count] do
          assert_raises(BoardMove::Invalid) { importer(path, mode: mode).run }
        end
      end
    end
  end

  test "a quota decrease after rehearsal rolls back all mail and discussion data" do
    previous_limit = ENV["RUBYBOARD_MEDIA_MIB"]
    ENV["RUBYBOARD_MEDIA_MIB"] = "0"
    @bytes = "a".b * 600.kilobytes
    @sent_bytes = "b".b * 600.kilobytes
    path = package("quota")
    trial = importer(path, mode: "retained")
    trial.run
    ENV["RUBYBOARD_MEDIA_MIB"] = "1"
    assert_no_difference %w[Member.count Forum.count Topic.count Post.count ImportedMessage.count ImportedRecipient.count ImportedMailFile.count MoveReceipt.count ImportReference.count] do
      assert_raises(BoardImage::Invalid) { importer(path, mode: "retained").run(apply: trial.approval) }
    end
    assert_equal 0, MediaBudget.used
    ENV["RUBYBOARD_MEDIA_MIB"] = "0"
    importer(path, mode: "retained").run(apply: trial.approval)
    assert_equal 1200.kilobytes, MediaBudget.used
    assert_empty ImportedMailFile.released
  ensure
    ENV["RUBYBOARD_MEDIA_MIB"] = previous_limit
  end

  private

  def importer(path, mode:, source: "club")
    BoardMove::Import.new(path, source: source, message_history: mode)
  end

  def mapped(kind, id, model, source: "club")
    model.find(ImportReference.find_by!(source: source, kind: kind, original_id: id).local_id)
  end

  def claim(member)
    identity = ArchiveIdentity.find_by!(member: member)
    ArchiveIdentity.claim!(identity.issue!(@owner, PASSWORD), PASSWORD, PASSWORD)
  end

  def enter(member)
    post session_path, params: { email: member.name, password: PASSWORD }
    assert_response :redirect
  end

  def download
    post personal_export_path, params: { current_password: PASSWORD }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read] }
    end
  end

  def file_records(zip)
    zip.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "mail_file" }
  end

  def assert_no_private_files(zip)
    assert_empty file_records(zip)
    assert_empty zip.keys.grep(%r{\Aprivate-files/})
    assert_not_includes zip.fetch("data.jsonl"), "Field notes.txt"
    assert_not_includes zip.fetch("data.jsonl"), "Original private comment"
  end

  def assert_private_file(zip, file, bytes)
    entry = "private-files/#{file.id}.bin"
    assert_equal [entry], zip.keys.grep(%r{\Aprivate-files/})
    assert_equal bytes, zip.fetch(entry).b
    assert_equal [file.id, file.imported_message_id, file.name, file.comment, true],
      file_records(zip).sole.values_at("id", "imported_message_id", "name", "comment", "included")
  end

  def package(name)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "phpbb33")
        records.add("forum", id: 1, name: "Fixture forum")
        records.add("topic", id: 1, title: "Synthetic topic", pinned: false, locked: false)
        records.add("post", id: 1, author: 1, name: "Alice", time: @sent, body: "Synthetic post")
        records.finish
      end
      out.add("section", id: 1, name: "Fixture section", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob Clare].each_with_index do |member, index|
        out.add("member", id: index + 1, name: member, time: @sent, signature: "", status: "active")
      end
      out.image("mail_file", @bytes, id: 501, mail: 81, name: "Field notes.txt", comment: "Original private comment", released: true)
      out.add("mail_item", id: 81, sender: 1, sent: false, time: @sent, imported_until: @deadline,
        subject: "Club business", body: "Retained recipient copy", recipients: [
          { member: 2, blind: true, kept: true, read: false }, { member: 3, blind: false, kept: false, read: false }
        ])
      out.add("mail_item", id: 82, sender: 1, sent: true, time: @sent, imported_until: @deadline,
        subject: "Earlier message", body: "Retained sender copy", recipients: [
          { member: 3, blind: false, kept: false, read: false }
        ])
      out.image("mail_file", @sent_bytes, id: 502, mail: 82, name: "Earlier notes.txt", released: true)
    end
    path
  end
end
