require "test_helper"

class MessageCopiesTest < ActionDispatch::IntegrationTest
  setup do
    @sender = create_member(name: "Pat")
    @reader = create_member(name: "Jo")
    @other = create_member(name: "Other")
    @root = Pathname.new(Dir.mktmpdir).realpath
    Forum.create!(category: Category.create!(name: "Club"), name: "Gallery")
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "removing the received copy keeps the other mailbox, report and rate limit intact" do
    owner = create_member(name: "Owner", role: "owner")
    SpamSetting.current.update!(new_contact_limit: 1)
    item = direct
    report = MessageReport.submit!(@reader, item.id, Report::CATEGORIES.keys.first)
    path = message_copy_path(side: "direct", id: item)
    get path
    assert_redirected_to new_session_path
    sign_in(owner)
    get path
    assert_response :not_found
    delete path, params: { confirm: "1" }
    assert_response :not_found
    reset!
    sign_in(@reader)
    get path
    assert_response :ok
    assert_includes response.headers["Cache-Control"], "no-store"
    refute_includes response.body, item.body
    delete path
    assert_response :unprocessable_content
    assert_select "[role=alert]"
    assert_includes PrivateMessage.unread_for(@reader), item
    delete path, params: { confirm: "1" }
    assert_redirected_to conversations_path
    assert_empty PrivateMessage.unread_for(@reader)
    assert_empty PrivateMessage.between(@reader, @sender)
    assert_empty PrivateMessage.latest_for(@reader, archived: true)
    assert_empty PrivateMessage.latest_for(@reader)
    assert_includes PrivateMessage.between(@sender, @reader), item
    assert_empty archive(@reader, "message")
    assert_equal [item.body], archive(@sender, "message").pluck("body")
    assert_equal item.body, MessageReport.reviewable_by(owner).find(report.id).body
    assert_raises(ActiveRecord::RecordNotFound) { MessageReport.source_for(@reader, item.id) }
    get conversation_path(@sender)
    assert_response :not_found
    delete path, params: { confirm: "1" }
    assert_response :not_found
    letter = export("one").fetch("mail_item").sole
    assert_equal true, letter["sent"]
    assert_equal [{ "member" => @reader.id, "blind" => false, "kept" => false, "read" => false }], letter["recipients"]
    MessageCopy.new(@sender, "direct", item.id).remove!
    assert_empty export("both").values_at("message", "mail_item").flatten
    assert_raises(SpamProtection::Blocked) { PrivateMessage.deliver!(@sender, @other.id, body: "Hi", key: SecureRandom.hex(16)) }
    assert_raises(PostingPolicy::Blocked) { PrivateMessage.deliver!(@sender, @reader.id, body: item.body, key: item.submission_key) }
    assert_equal 1, PrivateMessage.count
    assert_equal item.body, report.reload.body
    travel 181.days do
      PrivateMessage.purge_expired!
      assert_empty PrivateMessage.all
    end
  end

  test "a surviving reader and reply draft move together and do not collide with a stored letter" do
    item = direct
    letter = imported
    draft = ImportedMailDraft.create!(member: @reader, private_message: item, body: "Unsent reply", subject: "Re",
      addresses: { to: [@sender.id], bcc: [] }.to_json, expires_at: 4.days.from_now)
    sign_in(@sender)
    get conversation_path(@reader)
    path = message_copy_path(side: "direct", id: item)
    assert_select "a[href=?]", path
    delete path, params: { confirm: "1" }
    assert_redirected_to conversations_path
    assert_equal [item.id], PrivateMessage.unread_for(@reader).ids
    assert_equal ["message", item.id], draft.transfer.values_at("reply_type", "reply")
    package = export("survives")
    assert_empty package["message"]
    assert_equal 2, package["mail_item"].size
    retained = package["mail_item"].find { |row| row["body"] == item.body }
    refute_equal letter.id, retained["id"]
    refute retained["sent"]
    assert retained["recipients"].sole["kept"]
    assert_equal ["mail_item", retained["id"]], package["mail_draft"].sole.values_at("reply_type", "reply")
    make = -> { BoardMove::Import.new(@root.join("survives"), source: "roundtrip") }
    trial = make.call
    trial.run
    make.call.run(apply: trial.approval)
    copy = ImportedMailDraft.where.not(id: draft.id).sole
    assert_equal item.body, copy.imported_message.body
    assert_equal [copy.member_id], copy.imported_message.recipients.retained.pluck(:member_id)
    refute copy.imported_message.sent_copy?
    MessageCopy.new(@reader, "direct", item.id).remove!
    refute draft.reload.transfer.key?("reply")
    assert_equal "Unsent reply", draft.body
  end

  test "removal of an imported delivery revokes file and label access for that reader only" do
    letter = imported
    second = letter.recipients.create!(member: @other, kept: true, blind: true, opened: false)
    folder = ImportedMailFolder.create!(member: @reader, name: "Archive", declared: true)
    letter.filings.create!(imported_mail_folder: folder, sent: false)
    file = ImportedMailFile.hold!(message: letter, name: "invite.txt", bytes: "secret invitation")
    file.update!(released_at: Time.current)
    sign_in(@reader)
    url = imported_message_mail_file_path(letter, file)
    get url
    assert_response :ok
    get imported_message_path(letter)
    assert_select "a[href=?]", message_copy_path(side: "received", id: letter)
    assert_select "a[href=?]", message_copy_path(side: "sent", id: letter), count: 0
    delete message_copy_path(side: "sent", id: letter), params: { confirm: "1" }
    assert_response :not_found
    delete message_copy_path(side: "received", id: letter), params: { confirm: "1" }
    assert_redirected_to imported_messages_path
    get url
    assert_response :not_found
    get imported_message_path(letter)
    assert_response :not_found
    assert_empty archive(@reader, "imported_mail")
    assert_empty archive(@reader, "mail_file")
    assert_empty folder.filings
    assert_equal [letter.id], ImportedMessage.mailbox(@other, folder: "unread").ids
    assert_equal [@other.id], archive(@other, "imported_mail").sole["addresses"].pluck("id")
    assert_equal [@reader.id, @other.id], letter.addresses_for(@sender).pluck(:id)
    assert_equal [file.id], archive(@other, "mail_file").pluck("id")
    MessageCopy.new(@sender, "sent", letter.id).remove!
    assert_empty archive(@sender, "mail_file")
    assert second.reload.kept?
    assert_equal [false, true], export("blind")["mail_item"].sole["recipients"].pluck("kept")
    MessageCopy.new(@other, "received", letter.id).remove!
    refute ImportedMessage.exists?(letter.id)
    refute ImportedMailFile.exists?(file.id)
  end

  test "a self-addressed letter has separate controls and stale confirmations fail" do
    letter = imported(recipient: @sender)
    received = MessageCopy.new(@sender, "received", letter.id)
    stale = MessageCopy.new(@sender, "received", letter.id)
    sign_in(@sender)
    get imported_message_path(letter)
    %w[sent received].each { |side| assert_select "a[href=?]", message_copy_path(side: side, id: letter) }
    received.remove!
    assert_raises(ActiveRecord::RecordNotFound) { stale.remove! }
    assert_empty ImportedMessage.mailbox(@sender, folder: "received")
    assert_equal letter, ImportedMessage.mailbox(@sender, folder: "sent").sole
    remaining = MessageCopy.new(@sender, "sent", letter.id)
    travel 2.weeks do
      assert_raises(ActiveRecord::RecordNotFound) { remaining.remove! }
    end
    assert letter.reload.sent_copy?
  end

  test "discarded group deliveries cannot become named recipients on return" do
    letter = imported
    letter.address_groups.create!(blind: false, name: "Film club")
    letter.recipients.create!(member: @other, kept: true, via_group: true, blind: true, opened: true)
    MessageCopy.new(@other, "received", letter.id).remove!
    row = export("group")["mail_item"].sole
    assert_equal [@reader.id], row["recipients"].pluck("member")
    assert_equal ["Film club"], row["groups"].pluck("name")
    assert_empty archive(@other, "imported_mail")
  end

  private

  def direct
    PrivateMessage.deliver!(@sender, @reader.id, body: "Prints from the summer trip", key: SecureRandom.hex(16))
  end

  def imported(recipient: @reader)
    message = ImportedMessage.create!(sender: @sender, sent_copy: true, subject: "Old club",
      body: "Retained on paper", expires_at: 1.week.from_now)
    message.recipients.create!(member: recipient, kept: true, blind: false, opened: false)
    message
  end

  def archive(member, kind)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(file.read) do |zip|
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == kind }
    end
  ensure
    file&.close
  end

  def export(name)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Export.run(path)
    rows = Hash.new { |hash, key| hash[key] = [] }
    BoardMove::Package.new(path).each { |row| rows[row["type"]] << row }
    rows
  end
end
