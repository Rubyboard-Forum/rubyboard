require "test_helper"

class MailFoldersTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @owner = create_member(name: "MainHost", role: "owner")
    @row = {
      "id" => 1, "sender" => 1, "sent" => true, "time" => 2.days.ago.to_i,
      "subject" => "Super 8", "body" => "Reel one", "sent_labels" => ["Senders film"],
      "groups" => [{ "id" => 7, "blind" => true }],
      "recipients" => [
        { "member" => 2, "kept" => true, "read" => false, "blind" => true, "via_group" => true,
          "inbox" => false, "labels" => ["My <film>", "BeachRoll"], "replied" => true, "forwarded_message" => true },
        { "member" => 3, "kept" => true, "read" => true, "blind" => false, "labels" => ["BeachRoll"], "forwarded" => true },
        { "member" => 4, "kept" => true, "read" => false, "blind" => true, "via_group" => true }
      ]
    }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "copy status stays encrypted and reaches just the owner, including through another move" do
    sent = { "action" => "forwarded", "action_at" => @row["time"] + 500 }
    received = { "important" => true, "action" => "replied", "action_at" => @row["time"] + 123 }
    @row["sent_state"] = sent
    @row["recipients"].first["state"] = received
    import(write_package(@row), "club")
    letter = ImportedMessage.sole
    alice, bob, clara = %w[Alice Bob Clara].map { |handle| claim(handle) }
    copy = letter.recipients.find_by!(member: bob)
    assert_equal sent, letter.sent_state
    assert_equal received, copy.copy_state
    assert_not_includes letter.sent_state_before_type_cast, sent["action_at"].to_s
    assert_not_includes copy.copy_state_before_type_cast, "important"
    assert_not_includes copy.copy_state_before_type_cast, received["action_at"].to_s

    enter(alice)
    get imported_message_path(letter)
    assert_select ".copy-status", 1
    assert_select ".copy-status", /Forwarded/
    assert_select ".copy-status time", 1
    assert_not_includes response.body, "Marked important"
    assert_equal({ "sent_state" => sent }, download(alice).sole.slice("state", "sent_state"))
    delete session_path
    bob.update!(locale: "es-ES")
    enter(bob)
    get imported_message_path(letter)
    assert_select ".copy-status", /Marcado como importante/
    assert_select ".copy-status", /Respondido/
    assert_select ".copy-status time", 1
    assert_equal({ "state" => received }, download(bob).sole.slice("state", "sent_state"))
    delete session_path
    enter(clara)
    get imported_message_path(letter)
    assert_select ".copy-status", 0
    assert_empty download(clara).sole.slice("state", "sent_state")
    delete session_path

    import(export("next"), "second")
    returned = ImportedMessage.order(:id).last
    assert_equal sent, returned.sent_state
    assert_equal [received], returned.recipients.map(&:copy_state).compact
    MessageCopy.new(alice, "sent", letter.id).remove!
    assert_nil letter.reload.sent_state
    assert_equal received, copy.reload.copy_state
    MessageCopy.new(bob, "received", letter.id).remove!
    assert_nil copy.reload.copy_state
    assert_empty download(bob)
    assert_empty download(alice)
    assert_nil letter.reload.sent_state_for(clara)
    travel 181.days do
      assert_nil returned.sent_state_for(returned.sender)
      ImportedMessage.purge_expired!(Time.current)
      assert_empty ImportedMessage.all
      assert_empty ImportedRecipient.all
    end
  end

  test "historical receipts survive another move and remain visible only to each copy owner" do
    row = @row.deep_dup.except("groups")
    row["recipients"].each { |copy| copy.delete("via_group") }
    row["recipients"].first["state"] = { "receipt" => 1 }
    row["recipients"].second.merge!("state" => { "receipt" => 2 }, "read_at" => row["time"] + 100)
    import(write_package(row), "receipts")
    letter = ImportedMessage.sole
    alice, bob, clara, dave = %w[Alice Bob Clara Darkroom].map { |handle| claim(handle) }
    pending = letter.recipients.find_by!(member: bob)
    completed = letter.recipients.find_by!(member: clara)
    assert_equal({ "receipt" => 1 }, pending.copy_state)
    assert_equal({ "receipt" => 2 }, completed.copy_state)
    refute_includes pending.copy_state_before_type_cast, "receipt"
    assert_empty download(alice).sole.slice("state", "sent_state")
    assert_empty download(dave).sole.slice("state", "sent_state")
    assert_equal({ "receipt" => 1 }, download(bob).sole.fetch("state"))
    assert_equal({ "receipt" => 2 }, download(clara).sole.fetch("state"))
    enter(bob)
    assert_no_difference ["PrivateMessage.count", "ImportedMessage.count", "Alert.count", "AlertMail.count"] do
      get imported_message_path(letter, folder: "received")
      assert_response :ok
    end
    assert pending.reload.opened?
    assert_equal({ "receipt" => 1 }, pending.copy_state)
    delete session_path

    import(export("receipt-return"), "receipts-again")
    returned = ImportedMessage.order(:id).last
    assert_equal [{ "receipt" => 1 }, { "receipt" => 2 }], returned.recipients.map(&:copy_state).compact.sort_by { |state| state["receipt"] }
    MessageCopy.new(bob, "received", letter.id).remove!
    assert_nil pending.reload.copy_state
    assert_equal({ "receipt" => 2 }, completed.reload.copy_state)
  end

  test "sent and received copies to oneself keep separate status, including closure" do
    sent = { "important" => true }
    received = { "action" => "replied", "action_at" => @row["time"] + 65 }
    @row["sent_state"] = sent
    @row["recipients"].first.merge!("member" => 1, "state" => received)
    import(write_package(@row), "club")
    letter = ImportedMessage.sole
    alice = claim("Alice")
    enter(alice)
    get imported_message_path(letter, folder: "sent")
    assert_select ".copy-status", 1
    assert_select ".copy-status", /Marked important/
    get imported_message_path(letter, folder: "received")
    assert_select ".copy-status", 1
    assert_select ".copy-status", /Replied/
    assert_not_includes response.body, "Marked important"
    assert_equal [sent, received], download(alice).sole.values_at("sent_state", "state")
    AccountClosure.reapply!(alice, confirmation: alice.name)
    assert_nil letter.reload.sent_state
    assert_nil letter.recipients.find_by!(member: alice).copy_state
    assert_equal @row["body"], letter.body
  end

  test "reject invented actions, wrong copy and incoherent owner status" do
    date = @row["time"] + 1
    status = { "action" => "replied", "action_at" => date }
    [nil, {}, true, { "important" => 1 }, { "important" => false }, { "action" => "replied" },
      { "action_at" => date }, status.merge("extra" => true), status.merge("action" => "forwarded"),
      status.merge("action_at" => date - 2), status.merge("action_at" => Time.current.to_i + 600),
      status.merge("action_at" => date.to_s)].each do |bad|
      item = @row.deep_dup
      item["recipients"].first["state"] = bad
      assert_raises(BoardMove::Invalid) { BoardMove::MailItem.validate!(item) }
    end
    item = @row.deep_dup
    item["recipients"].first["state"] = status
    assert_raises(BoardMove::Invalid) { BoardMove::MailItem.validate!(item.merge("imported_until" => date)) }
    item["recipients"].second["kept"] = false
    item["recipients"][1] = item["recipients"].second.slice("member", "kept", "read", "blind").merge("state" => { "important" => true })
    assert_raises(BoardMove::Invalid) { BoardMove::MailItem.validate!(item) }
    senderless = @row.except("sent_labels").merge("sent" => false, "sent_state" => status)
    assert_raises(BoardMove::Invalid) { BoardMove::MailItem.validate!(senderless) }
  end

  test "a folder filters retained copies without revealing another addressee or their filing choices" do
    import(write_package(@row), "club")
    letter = ImportedMessage.sole
    alice, bob, clara = %w[Alice Bob Clara].map { |handle| claim(handle) }
    assert_equal 4, ImportedMailFolder.count
    assert_equal 2, ImportedMailFolder.all.count { |folder| folder.name == "BeachRoll" }
    assert_not_includes ImportedMailGroup.sole.name_before_type_cast, "Old readers"
    assert_not_includes ImportedMailFolder.first.name_before_type_cast, "Senders film"
    foreign = ImportedMailFolder.find_by!(member: clara)
    label = ImportedMailFolder.visible_to(bob).find { |f| f.name == "My <film>" }
    assert_empty foreign.letters_for(bob, folder: "all")
    assert_equal [letter], label.letters_for(bob, folder: "unread").to_a
    enter(bob)
    get imported_messages_path(label: foreign.id)
    assert_response :not_found
    get imported_messages_path(label: label.id)
    assert_response :ok
    assert_select "option[selected]", text: "My <film>"
    assert_includes response.body, "My &lt;film&gt;"
    assert_includes response.body, "Super 8"
    get imported_messages_path(folder: "inbox")
    assert_not_includes response.body, "Super 8"
    get imported_message_path(letter, folder: "inbox")
    assert_response :not_found
    get imported_message_path(letter)
    assert_response :ok
    assert_includes response.body, "Delivered through a group"
    assert_includes response.body, "My &lt;film&gt;"
    assert_includes response.body, "forwarded to you"
    ["Old readers", "Senders film", "Clara", "Darkroom", "Bcc"].each { |text| assert_not_includes response.body, text }
    assert_empty label.letters_for(bob, folder: "unread")
    copy = download(bob, forbidden: ["Old readers", "Clara", "Darkroom", "Senders film"]).sole
    assert_equal ["My <film>", "BeachRoll"], copy["labels"]
    assert_equal [true, false, true, true, true], copy.values_at("via_group", "inbox", "read", "replied", "forwarded_message")
    assert_equal [{ "id" => bob.id, "name" => "Bob", "via_group" => true }], copy["addresses"]
    assert_not copy.key?("groups")
    assert_not copy.key?("forwarded")
    assert_not copy.key?("sent_labels")
    assert ImportedMessage.mailbox(clara, folder: "inbox").exists?
    assert_equal true, download(clara).sole["forwarded"]
    delete session_path
    enter(alice)
    get imported_messages_path(folder: "sent")
    assert_response :ok
    assert_includes response.body, "Clara +1"
    assert_not_includes response.body, "Darkroom"
    get imported_message_path(letter, folder: "sent")
    assert_includes response.body, "Old readers"
    assert_includes response.body, "Senders film"
    assert_includes response.body, "Clara"
    %w[Bob Darkroom BeachRoll].each { |text| assert_not_includes response.body, text }
    sent = download(alice, forbidden: %w[Bob Darkroom BeachRoll]).sole
    assert_equal [{ "name" => "Old readers", "blind" => true }], sent["groups"]
    assert_equal ["Clara"], sent["addresses"].pluck("name")
    assert_equal ["Senders film"], sent["sent_labels"]
    %w[labels via_group read replied forwarded].each { |key| assert_not sent.key?(key) }
    delete session_path

    Group.sole.members << @owner
    sign_in @owner
    get imported_message_path(letter)
    assert_response :not_found
    get imported_messages_path(label: label.id)
    assert_response :not_found
    assert_empty download(@owner)
  end

  test "the offline copy and a second move preserve header history including retired groups" do
    sent_only = @row.merge("id" => 2, "recipients" => [], "subject" => "Stored copy")
    import(write_package(@row, sent_only), "club")
    alice = Member.find_by!(name: "Alice")
    assert_equal ["My <film>", "BeachRoll"], download(Member.find_by!(name: "Bob")).sole.fetch("labels")
    assert_equal 1, ImportedMailFolder.where(member: alice).count
    assert_equal 2, ImportedMailGroup.count
    original = Group.sole
    original.update!(name: "New readers")
    assert_equal ["Old readers"], download(alice).map { |record| record["groups"].sole["name"] }.uniq
    first = export("next")
    import(first, "second")
    assert_equal 4, ImportedMessage.count
    assert_equal 8, ImportedMailFolder.count
    assert_equal 2, ImportedRecipient.where(via_group: true, replied: true, inbox: false).count
    assert_equal Group.ids.sort, ImportedMailGroup.distinct.pluck(:group_id).sort
    original.destroy!
    assert_equal 2, ImportedMailGroup.where(group_id: nil).count
    retired = export("retired")
    import(retired, "third")
    assert_equal 4, ImportedMailGroup.where(group_id: nil).count
    assert_equal ["Old readers"], ImportedMailGroup.all.map(&:name).uniq
    enter(claim("Alice"))
    get imported_messages_path(folder: "sent")
    assert_response :ok
    assert_includes response.body, "Group · Old readers"
    assert_not_includes response.body, "New readers"
    travel 181.days do
      assert_empty ImportedMailFolder.visible_to(alice.reload)
      assert_empty download(alice)
      assert_equal 8, ImportedMessage.purge_expired!(Time.current)
      [ImportedMailFolder, ImportedMailFiling, ImportedRecipient, ImportedMailGroup].each { |model| assert_empty model.all }
    end
  end

  test "opening the sent folder does not mark a separate self delivery read" do
    copy = @row["recipients"].first.merge("member" => 1)
    import(write_package(@row.merge("recipients" => [copy])), "club")
    alice = claim("Alice")
    enter(alice)
    sent = ImportedMailFolder.visible_to(alice).find { |folder| folder.name == "Senders film" }
    get imported_messages_path(label: sent.id)
    letter = ImportedMessage.sole
    assert_select "a[href=?]", imported_message_path(letter, label: sent.id, copy: "sent"), text: "Super 8"
    get imported_message_path(letter, folder: "sent")
    assert_not ImportedRecipient.sole.opened?
    assert_not_includes response.body, "BeachRoll"
    get imported_message_path(letter, folder: "received")
    assert ImportedRecipient.sole.opened?
    assert_includes response.body, "BeachRoll"
  end

  test "invalid folders or group references abort the move" do
    [
      ->(row, _) { row["groups"].first["id"] = 6 },
      ->(row, _) { row["groups"] *= 2 },
      ->(row, _) { row.delete("groups") },
      ->(row, _) { row["sent"] = false },
      ->(_, copy) { copy["blind"] = false },
      ->(_, copy) { copy["kept"] = false },
      ->(_, copy) { copy.delete("labels") },
      ->(_, copy) { copy["labels"] = ["BeachRoll", "BeachRoll"] },
      ->(_, copy) { copy["labels"] = ["b" * 101] },
      ->(_, copy) { copy["labels"] = ["BeachRoll\nJuly"] },
      ->(_, copy) { copy["replied"] = "true" }
    ].each do |change|
      row = @row.deep_dup
      change.call(row, row["recipients"].first)
      move = BoardMove::Import.new(write_package(row), source: "invalid")
      assert_raises(BoardMove::Invalid) { move.run }
      assert_empty ImportedMailFolder.all
      assert_empty ImportedMessage.all
      assert_empty Group.all
    end
  end

  test "a direct record cannot silently create or expose a deleted private copy" do
    message = @row.slice("id", "sender", "time", "body", "subject").merge("recipient" => 2, "read" => true)
    flags = { "kept" => false, "sent" => false, "blind" => true, "via_group" => true, "labels" => ["Private"],
      "inbox" => false, "forwarded" => true, "recipients" => [] }
    flags.each do |key, flag|
      move = BoardMove::Import.new(write_package(message.merge(key => flag), kind: "message"), source: "invalid")
      assert_raises(BoardMove::Invalid) { move.run }
      assert_empty PrivateMessage.all
    end
    mixed = @row.merge("recipient" => 1)
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(write_package(mixed), source: "mixed").run }
  end

  test "large envelopes round trip as a single record and incomplete address lists fail closed" do
    recipients = Array.new(4096) do |index|
      @row["recipients"].first.merge("member" => index + 2, "labels" => ["旅" * 100])
    end
    envelope = @row.merge("recipients" => recipients)
    path = write_package(envelope, @row.merge("id" => 2))
    package = BoardMove::Package.new(path)
    items = []
    counts = package.each { |row| items << row if row["type"] == "mail_item" }
    assert_equal 2, counts["mail_item"]
    assert_equal [envelope, @row.merge("id" => 2)], items.map { |row| row.except("type") }
    file = path.join("records.jsonl")
    lines = file.readlines
    assert lines.all? { |line| line.bytesize <= BoardMove::Package::MAX_LINE }
    start = lines.index { |line| line.include?('"type":"mail_part"') }
    assert start
    [->(rows) { rows.delete_at(start) },
     ->(rows) { rows[start + 1] = rows[start + 2] },
     ->(rows) { rows[start] = rows[start].sub('"id":1', '"id":3') },
     ->(rows) { rows[start + 1] = rows[start + 1].sub('"member":2,', '"member":3,') }].each do |change|
      altered = lines.dup
      change.call(altered)
      file.write(altered.join)
      assert_raises(BoardMove::Invalid) do
        BoardMove::Package.new(path).each { |row| flunk "Partial delivery" if row["type"] == "mail_item" }
      end
    end
  end

  private

  def enter(member)
    post session_path, params: { email: member.name, password: PASSWORD }
    assert_response :redirect
  end

  def claim(handle)
    account = ArchiveIdentity.find_by!(member: Member.find_by!(name: handle))
    ArchiveIdentity.claim!(account.issue!(@owner, PASSWORD), PASSWORD, PASSWORD)
  end

  def download(member, forbidden: [])
    io = PersonalArchive.new(member).build
    Zip::File.open_buffer(io.read) do |zip|
      writing = zip.read("My writing.txt")
      forbidden.each { |text| assert_not_includes writing, text }
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "imported_mail" }
    end
  ensure
    io&.close
  end

  def write_package(*rows, kind: "mail_item")
    path = @root.join(SecureRandom.hex(5)).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, "phpbb33")
        discussion.add("forum", id: 1, name: "Old cameras")
        discussion.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob Clara Darkroom].each.with_index(1) do |name, id|
        out.add("member", id: id, name: name, time: @row["time"], signature: "", status: "active")
      end
      out.add("access_group", id: 7, table: "groups", name: "Old readers", data: {})
      rows.each { |row| out.add(kind, **row) }
    end
    path
  end

  def import(path, source)
    trial = BoardMove::Import.new(path, source: source)
    trial.run
    [ImportedMailFolder, ImportedMailFiling, ImportedMailGroup].each { |model| assert_empty model.all } if source == "club"
    BoardMove::Import.new(path, source: source).run(apply: trial.approval)
  end

  def export(name)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(path)
    path
  end
end
