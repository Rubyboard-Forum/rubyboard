require "test_helper"

class ImportedMessagesTest < ActionDispatch::IntegrationTest
  setup do
    @sender = create_member(name: "Author")
    @bob = create_member(name: "Bob")
    @blind = create_member(name: "InvisibleReader")
    @deleted = create_member(name: "GoneReader")
    @owner = create_member(name: "Reviewer", role: "owner")
    @letter = ImportedMessage.create!(sender: @sender, sent_copy: true, subject: "Darkroom <trip>",
      body: "Inside <script>alert(1)</script>", created_at: 4.years.ago, expires_at: 48.hours.from_now)
    @bob_copy = @letter.recipients.create!(member: @bob, kept: true, blind: false, opened: false)
    @blind_copy = @letter.recipients.create!(member: @blind, kept: true, blind: true, opened: false)
    @old_copy = @letter.recipients.create!(member: @deleted, kept: false, blind: true, opened: false)
  end

  test "only surviving copies are readable, including by direct link, with no administrator exception" do
    get imported_message_path(@letter)
    assert_redirected_to new_session_path
    [@deleted, @owner].each do |actor|
      sign_in actor
      get conversations_path
      assert_response :ok
      assert_select "a[href=?]", imported_messages_path, count: 0
      get imported_messages_path
      assert_select "a[href=?]", imported_message_path(@letter), count: 0
      get imported_message_path(@letter, show_once: 1)
      assert_response :not_found
      assert_not_includes response.body, "Darkroom"
      assert_not_includes response.body, "Inside"
      assert_empty archive_rows(actor)
      delete session_path
    end
    sign_in @sender
    get imported_message_path(@letter)
    assert_response :ok
    assert_includes response.body, "InvisibleReader"
    assert_includes response.body, "GoneReader"
    assert_includes response.body, "Bcc"
    assert_select "a[href*='message-reports/new']", count: 0
    assert_not @bob_copy.reload.opened?
    delete session_path
    ImportedMessage.where(id: @letter.id).update_all(sent_copy: false)
    sign_in @sender
    get imported_message_path(@letter)
    assert_response :not_found
    assert_empty archive_rows(@sender)
  end

  test "inbox, read flags and thread actions are private to the current holder" do
    sign_in @bob
    get conversations_path
    assert_select "a[href=?]", imported_messages_path, "Imported mail"
    get imported_messages_path(folder: "unread")
    assert_response :ok
    assert_select "a[href=?]", imported_message_path(@letter, folder: "unread"), "Darkroom <trip>"
    assert_not @bob_copy.reload.opened?
    get imported_message_path(@letter)
    assert_response :ok
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_includes response.body, "Inside &lt;script&gt;"
    assert_not_includes response.body, "InvisibleReader"
    assert_not_includes response.body, "GoneReader"
    assert_not_includes response.body, "Bcc"
    assert_select "a[href=?]", new_conversation_path(recipient_id: @sender.id)
    assert @bob_copy.reload.opened?
    assert_not @blind_copy.reload.opened?
    assert_not @old_copy.reload.opened?
    get imported_messages_path(folder: "unread")
    assert_select "a[href=?]", imported_message_path(@letter), count: 0
    get imported_messages_path(folder: "sent")
    assert_select "a[href=?]", imported_message_path(@letter), count: 0
    delete session_path
    sign_in @blind
    get imported_message_path(@letter)
    assert_response :ok
    assert_includes response.body, "Bcc"
    assert_not_includes response.body, "Bob"
    assert_not_includes response.body, "GoneReader"
    assert @blind_copy.reload.opened?
    assert_empty PrivateMessage.all
  end

  test "opening the sent copy of a self-addressed message keeps the inbox copy unread" do
    delivery = @letter.recipients.create!(member: @sender, kept: true, blind: false, opened: false)
    sign_in @sender
    get imported_messages_path(folder: "sent")
    assert_response :ok
    assert_includes response.body, "To Bob +3"
    assert_select "a[href=?]", imported_message_path(@letter, folder: "sent")
    get imported_message_path(@letter, folder: "sent")
    assert_response :ok
    assert_not delivery.reload.opened?
    get imported_message_path(@letter, folder: "unknown")
    assert_response :not_found
    get imported_message_path(@letter)
    assert delivery.reload.opened?
    assert_not @bob_copy.reload.opened?
    delete session_path
    sign_in @bob
    get imported_message_path(@letter, folder: "sent")
    assert_response :not_found
    assert_not @bob_copy.reload.opened?
  end

  test "a personal archive shows only the permitted header and the reader's own state" do
    sent = archive_rows(@sender).sole
    assert sent["sent"]
    assert_equal [@bob.id, @blind.id, @deleted.id].sort, sent["addresses"].map { |r| r["id"] }.sort
    refute sent.key?("read")
    sent["addresses"].each { |address| assert_equal %w[blind id name], address.keys.sort }
    incoming = archive_rows(@bob).sole
    assert_equal [{ "id" => @bob.id, "name" => "Bob", "blind" => false }], incoming["addresses"]
    assert_equal false, incoming["read"]
    assert_equal @letter.body, incoming["body"]
    refute @bob_copy.reload.opened?
    row = archive_rows(@blind).sole
    assert_equal [@blind.id], row["addresses"].map { |r| r["id"] }
    assert row["addresses"].first["blind"]
    attrs = ImportedMessage.connection.select_one("SELECT body,subject FROM imported_messages WHERE id=#{@letter.id}")
    assert_not_includes attrs["body"], "Inside"
    assert_not_includes attrs["subject"], "Darkroom"
  end

  test "ignore covers list previews, direct links and unread counts" do
    ConversationIgnore.create!(member: @bob, peer: @sender)
    sign_in @bob
    get imported_messages_path
    assert_not_includes response.body, "Darkroom"
    assert_empty ImportedMessage.mailbox(@bob, folder: "unread")
    get imported_message_path(@letter)
    assert_not_includes response.body, "Inside"
    assert_not @bob_copy.reload.opened?
    get imported_message_path(@letter, show_once: 1)
    assert_includes response.body, "Inside"
    assert @bob_copy.reload.opened?
  end

  test "only holders can report their own received copy and no co-recipient can review it even after expiry" do
    @blind.update!(role: "owner")
    sign_in @bob
    get new_message_report_path(imported_recipient_id: @blind_copy.id)
    assert_response :not_found
    post message_reports_path, params: { imported_recipient_id: @old_copy.id, category: "privacy" }
    assert_response :not_found
    post message_reports_path, params: { message_id: "14", imported_recipient_id: @bob_copy.id, category: "privacy" }
    assert_response :not_found
    get new_message_report_path(imported_recipient_id: @bob_copy.id)
    assert_response :ok
    assert_select "input[name=imported_recipient_id][value=?]", @bob_copy.id.to_s
    assert_not_includes response.body, "InvisibleReader"
    form = assert_select("form[action=?]", message_reports_path, count: 1).first
    fields = form.css("input[type=hidden]").to_h { |input| [input["name"], input["value"]] }
    assert_difference "MessageReport.count", 1 do
      post form["action"], params: fields.merge(category: "privacy")
    end
    assert_redirected_to imported_messages_path
    report = MessageReport.sole
    assert_nil report.private_message_id
    assert_equal @bob_copy.id, report.imported_recipient_id
    assert_equal @letter.body, report.body
    assert_empty MessageReport.reviewable_by(@blind)
    assert_equal [report], MessageReport.reviewable_by(@owner).to_a
    post message_reports_path, params: { imported_recipient_id: @bob_copy.id, category: "privacy" }
    assert_response :unprocessable_content
    delete session_path
    sign_in @owner
    get message_report_path(report)
    assert_response :ok
    assert_includes response.body, "Inside"
    assert_not_includes response.body, "InvisibleReader"
    assert_not_includes response.body, "GoneReader"
    travel 3.days do
      assert_empty ImportedMessage.mailbox(@bob)
      assert_empty archive_rows(@bob)
      PrivateMessage.purge_expired!
      assert_empty ImportedRecipient.all
      assert_empty MessageReport.reviewable_by(@blind)
      assert_equal [report], MessageReport.reviewable_by(@owner).to_a
    end
    travel 91.days do
      PrivateMessage.purge_expired!
      assert_empty MessageReportConflict.all
      assert_empty MessageReport.all
    end
  end

  test "a hidden owner cannot review, and the report form never reveals their participation" do
    BoardSetting.current.update!(abuse_contact_email: "safety@example.test")
    sign_in @bob
    get new_message_report_path(imported_recipient_id: @bob_copy.id)
    assert_response :ok
    visible_text = css_select(".mailbox").text.squish
    @letter.recipients.create!(member: @owner, kept: true, blind: true, opened: false)
    get new_message_report_path(imported_recipient_id: @bob_copy.id)
    assert_equal visible_text, css_select(".mailbox").text.squish
    assert_select "form[action=?]", message_reports_path, count: 1
    assert_select "a[href=?]", "mailto:safety@example.test"
    assert_difference "MessageReport.count", 1 do
      post message_reports_path, params: { imported_recipient_id: @bob_copy.id, category: "privacy" }
      assert_redirected_to imported_messages_path
    end
    get mine_message_reports_path
    assert_includes response.body, "may expire without review"
    assert_select "a[href=?]", "mailto:safety@example.test"
    assert_empty MessageReport.reviewable_by(@owner)
    independent = create_member(name: "NewHost", role: "owner")
    assert_equal [MessageReport.sole], MessageReport.reviewable_by(independent).to_a
  end

  private

  def archive_rows(member)
    stream = PersonalArchive.new(member).build
    rows = []
    Zip::File.open_buffer(stream.read) do |zip|
      rows = zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "imported_mail" }
      if member == @bob
        assert_not_includes zip.read("My writing.txt"), "InvisibleReader"
        assert_not_includes zip.read("My writing.txt"), "GoneReader"
      end
    end
    rows
  ensure
    stream&.close
  end
end
