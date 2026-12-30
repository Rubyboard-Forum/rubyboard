require "test_helper"

class ImportedRecipientTimesTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @time = 3.days.ago.to_i
    @read_at = @time + 120
    @deadline = 10.days.from_now.to_i
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "known read times survive private package import, export and a second approved move" do
    path = write_package("old")
    move(path, "old")
    letter = ImportedMessage.sole
    known, unknown, unread, removed = letter.recipients.order(:id)
    assert_equal Time.at(@read_at).utc, known.opened_at
    assert known.opened?
    assert unknown.opened?
    assert_nil unknown.opened_at
    refute unread.opened?
    assert_nil unread.opened_at
    refute removed.kept?
    assert_nil removed.opened_at
    assert_equal Time.at(@deadline).utc, letter.expires_at

    rows = export("return")
    copies = rows.fetch("mail_item").sole.fetch("recipients").index_by { |copy| copy["member"] }
    assert_equal @read_at, copies.fetch(known.member_id).fetch("read_at")
    [unknown, unread, removed].each { |copy| refute copies.fetch(copy.member_id).key?("read_at") }
    assert_equal @deadline, rows["mail_item"].sole.fetch("imported_until")
    move(@root.join("return"), "return")
    returned = ImportedMessage.where.not(id: letter.id).sole
    assert_equal [@read_at], returned.recipients.map(&:opened_at).compact.map(&:to_i)
    assert_equal letter.expires_at, returned.expires_at
  end

  test "bad private read times cannot commit any accounts, deliveries or receipts" do
    [
      ->(row) { row["recipients"][0]["read_at"] = @time - 1 },
      ->(row) { row["recipients"][0]["read_at"] = @deadline },
      ->(row) { row["recipients"][0]["read_at"] = 1.hour.from_now.to_i },
      ->(row) { row["recipients"][0]["read_at"] = @read_at.to_s },
      ->(row) { row["recipients"][2]["read_at"] = @read_at },
      ->(row) { row["recipients"][3]["read_at"] = @read_at }
    ].each_with_index do |alter, index|
      path = write_package("bad#{index}") { |row| alter.call(row) }
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "bad").run }
      assert_empty ImportedMessage.all
      assert_empty ImportedRecipient.all
      assert_empty Member.all
      assert_empty MoveReceipt.all
    end
  end

  test "only an actual retained recipient opening records a real time and only its owner can download it" do
    sender = create_member(name: "Author")
    reader = create_member(name: "Reader")
    blind = create_member(name: "Blind")
    unknown = create_member(name: "Unknown")
    outsider = create_member(name: "Host", role: "owner")
    letter = ImportedMessage.create!(sender: sender, sent_copy: true, subject: "Old letter", body: "Private note",
      created_at: Time.at(@time), expires_at: Time.at(@deadline))
    own = letter.recipients.create!(member: reader, kept: true, blind: false, opened: false)
    other = letter.recipients.create!(member: blind, kept: true, blind: true, opened: true, opened_at: Time.at(@read_at).utc)
    historical = letter.recipients.create!(member: unknown, kept: true, blind: false, opened: true)

    sign_in(sender)
    get imported_message_path(letter, folder: "sent")
    assert_response :ok
    assert_nil own.reload.opened_at
    assert_nil archive_rows(sender).sole["read_at"]
    refute archive_rows(sender).sole.key?("read")
    delete session_path
    sign_in(outsider)
    get imported_message_path(letter)
    assert_response :not_found
    assert_empty archive_rows(outsider)

    delete session_path
    sign_in(unknown)
    get imported_message_path(letter)
    assert_response :ok
    assert historical.reload.opened?
    assert_nil historical.opened_at
    historical_row = archive_rows(unknown).sole
    assert historical_row["read"]
    refute historical_row.key?("read_at")

    delete session_path
    sign_in(reader)
    ConversationIgnore.create!(member: reader, peer: sender)
    get imported_messages_path
    assert_nil own.reload.opened_at
    get imported_message_path(letter)
    assert_response :ok
    assert_nil own.reload.opened_at
    assert_nil archive_rows(reader).sole["read_at"]
    refute own.reload.opened?
    head imported_message_path(letter, show_once: 1)
    assert_response :ok
    assert_nil own.reload.opened_at
    stale = ImportedRecipient.find(own.id)
    travel_to Time.current.change(usec: 123456), with_usec: true do
      get imported_message_path(letter, show_once: 1)
      assert_response :ok
      assert own.reload.opened?
      assert_equal Time.current.utc, own.opened_at
      first = own.opened_at
      travel 1.minute
      stale.mark_opened!(reader)
      get imported_message_path(letter, show_once: 1)
      assert_equal first, own.reload.opened_at
      assert_equal first.iso8601(6), archive_rows(reader).sole.fetch("read_at")
      assert_equal Time.at(@read_at).utc.iso8601(6), archive_rows(blind).sole.fetch("read_at")
      refute archive_rows(sender).sole.key?("read_at")

      delete message_copy_path(side: "received", id: letter), params: { confirm: "1" }
      assert_redirected_to imported_messages_path
      refute own.reload.kept?
      refute own.opened?
      assert_nil own.opened_at
      assert_empty archive_rows(reader)
      assert_equal Time.at(@read_at).utc, other.reload.opened_at
      own.mark_opened!(reader)
      assert_nil own.reload.opened_at
      assert_database_error(ActiveRecord::StatementInvalid) { own.update_columns(opened_at: Time.current) }
    end
    travel_to Time.at(@deadline + 1).utc do
      delete session_path
      sign_in(blind)
      get imported_message_path(letter)
      assert_response :not_found
      assert_empty archive_rows(blind)
      assert_equal Time.at(@read_at).utc, other.reload.opened_at
      assert_equal 1, ImportedMessage.purge_expired!(Time.current)
      refute ImportedRecipient.exists?(other.id)
    end
  end

  test "direct survivor export preserves known time only with a retained received copy" do
    Forum.create!(category: Category.create!(name: "Club"), name: "Gallery")
    sender = create_member(name: "Author")
    reader = create_member(name: "Reader")
    known = direct(sender, reader, "Known", read_at: Time.at(@read_at).utc)
    unknown = direct(sender, reader, "Unknown", read_at: Time.at(@time).utc, read_time_unknown: true)
    unread = direct(sender, reader, "Unread")
    deleted = direct(sender, reader, "Removed", read_at: Time.at(@read_at).utc)
    [known, unknown, unread].each { |item| MessageCopy.new(sender, "direct", item.id).remove! }
    MessageCopy.new(reader, "direct", deleted.id).remove!

    rows = export("survivors").fetch("mail_item").index_by { |row| row.fetch("body") }
    assert_equal [false, true, true, @read_at], [rows["Known"]["sent"], *rows["Known"]["recipients"].sole.values_at("kept", "read", "read_at")]
    assert rows["Unknown"]["recipients"].sole["read"]
    refute rows["Unknown"]["recipients"].sole.key?("read_at")
    refute rows["Unread"]["recipients"].sole["read"]
    refute rows["Unread"]["recipients"].sole.key?("read_at")
    refute rows["Removed"]["recipients"].sole["kept"]
    refute rows["Removed"]["recipients"].sole.key?("read_at")

    move(@root.join("survivors"), "return")
    returned = ImportedMessage.all.detect { |letter| letter.body == "Known" }
    assert_equal @read_at, returned.recipients.sole.opened_at.to_i
    assert_nil ImportedMessage.all.detect { |letter| letter.body == "Unknown" }.recipients.sole.opened_at
  end

  test "final fractional second read keeps its real date locally and reports an unrepresentable package timestamp" do
    Forum.create!(category: Category.create!(name: "Club"), name: "Gallery")
    sender = create_member(name: "Author")
    reader = create_member(name: "Reader")
    at = Time.at(Time.current.to_i, 100000).utc
    travel_to at, with_usec: true do
      letter = ImportedMessage.create!(sender: sender, sent_copy: true, body: "Final second",
        created_at: at - 1.day, expires_at: at + 0.8.seconds)
      copy = letter.recipients.create!(member: reader, kept: true, blind: false, opened: false)
      copy.mark_opened!(reader)
      assert_equal at, copy.reload.opened_at
      rows = export("boundary")
      refute rows["mail_item"].sole["recipients"].sole.key?("read_at")
      assert rows["mail_item"].sole["recipients"].sole["read"]
      assert_includes rows["issue"].pluck("reason"), "read time outside transferable retention window"
    end
  end

  private

  def direct(sender, reader, body, **attributes)
    PrivateMessage.create!(sender: sender, recipient: reader, body: body,
      submission_key: SecureRandom.hex(16), created_at: Time.at(@time).utc, **attributes)
  end

  def archive_rows(member)
    stream = PersonalArchive.new(member).build
    Zip::File.open_buffer(stream.read) do |zip|
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "imported_mail" }
    end
  ensure
    stream&.close
  end

  def move(path, source)
    trial = BoardMove::Import.new(path, source: source)
    trial.run
    BoardMove::Import.new(path, source: source).run(apply: trial.approval)
  end

  def export(name)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(path)
    rows = Hash.new { |hash, key| hash[key] = [] }
    BoardMove::Package.new(path).each { |row| rows[row["type"]] << row }
    rows
  end

  def write_package(name)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Package.new(path).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, "rubyboard")
        discussion.add("forum", id: 1, name: "Old cameras")
        discussion.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Author Reader Blind Unread Removed].each_with_index do |handle, i|
        out.add("member", id: i + 1, name: handle, time: @time, signature: "", status: "active")
      end
      row = { "id" => 1, "sender" => 1, "sent" => true, "time" => @time, "imported_until" => @deadline,
        "body" => "Private letter", "recipients" => [
          { "member" => 2, "kept" => true, "read" => true, "blind" => true, "read_at" => @read_at },
          { "member" => 3, "kept" => true, "read" => true, "blind" => false },
          { "member" => 4, "kept" => true, "read" => false, "blind" => false },
          { "member" => 5, "kept" => false, "read" => false, "blind" => false }
        ] }
      yield row if block_given?
      out.add("mail_item", **row)
    end
    path
  end
end
