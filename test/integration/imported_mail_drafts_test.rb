require "test_helper"

class ImportedMailDraftsTest < ActionDispatch::IntegrationTest
  setup do
    @alice, @bob, @clare = %w[Alice Bob Clare].map { |name| create_member(name: name) }
    @draft = ImportedMailDraft.create!(member: @alice, subject: "Unsent <b>title</b>", body: "Quiet <script>hello</script>",
      addresses: JSON.generate(to: [@bob.id], bcc: [@clare.id]), expires_at: 3.days.from_now)
  end

  test "only the writer can read or copy draft text and copying never addresses a message" do
    get imported_mail_draft_path(@draft)
    assert_redirected_to new_session_path
    sign_in(@alice)
    assert_no_difference ["PrivateMessage.count", "ImportedMessage.count", "AlertMail.count", "ActionMailer::Base.deliveries.size"] do
      get conversations_path
      assert_select "a[href=?]", imported_mail_drafts_path
      get imported_mail_drafts_path
      assert_response :ok
      assert_select "a[href=?]", imported_mail_draft_path(@draft), text: @draft.subject
      get imported_mail_draft_path(@draft)
      assert_response :ok
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_includes response.body, "Quiet &lt;script&gt;"
      assert_includes response.body, "Bob"
      assert_includes response.body, "Clare"
      get new_conversation_path(draft_id: @draft.id, recipient_id: @bob.id)
      assert_response :ok
      assert_select "input[name=recipient_id]", count: 0
      assert_select "input[name=to]" do |inputs|
        assert_empty inputs.first["value"].to_s
      end
      assert_select "textarea[name=body]", text: @draft.body
    end
    data = zip_entries
    assert_includes data.fetch("My writing.txt"), "Quiet"
    row = data.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }.find { |r| r["type"] == "mail_draft" }
    assert_equal "Clare", row.fetch("bcc").first.fetch("name")
    assert_equal "Bob", row.fetch("to").first.fetch("name")
    assert_equal @draft.body, row["body"]
    @draft.reload
    assert_not_includes @draft.body_before_type_cast, "Quiet"
    assert_not_includes @draft.addresses_before_type_cast, '"bcc"'
  end

  test "a recipient, a blind recipient and board staff have no access even through exports" do
    [@bob, @clare, create_member(name: "Host", role: "owner")].each do |member|
      sign_in(member)
      get conversations_path
      assert_select "a[href=?]", imported_mail_drafts_path, count: 0
      get imported_mail_drafts_path
      assert_not_includes response.body, "Unsent &lt;b&gt;"
      get imported_mail_draft_path(@draft)
      assert_response :not_found
      get new_conversation_path(draft_id: @draft.id)
      assert_response :not_found
      assert_not_includes zip_entries.values.join, "Quiet"
      delete session_path
    end
  end

  test "closure deletes only unsent drafts owned by the closing member" do
    other = ImportedMailDraft.create!(member: @bob, subject: "Reply", body: "A private reply",
      addresses: JSON.generate(to: [@alice.id], bcc: []), expires_at: 4.days.from_now)
    AccountClosure.reapply!(@alice, confirmation: @alice.name)
    assert_equal other, ImportedMailDraft.sole
    assert_not ImportedMailDraft.exists?(@draft.id)
  end

  test "long text remains readable without truncation and the retention job removes it" do
    @draft.update!(body: "a" * 4500)
    sign_in(@alice)
    get imported_mail_draft_path(@draft)
    assert_includes response.body, @draft.body
    assert_select "a[href=?]", new_conversation_path(draft_id: @draft.id), count: 0
    get new_conversation_path(draft_id: @draft.id)
    assert_redirected_to imported_mail_draft_path(@draft)
    travel 4.days do
      sign_in(@alice)
      get imported_mail_draft_path(@draft)
      assert_response :not_found
      assert_not_includes zip_entries.fetch("data.jsonl"), @draft.body
      assert_difference "ImportedMailDraft.count", -1 do
        PrivateMessage.purge_expired!
      end
    end
  end

  private

  def zip_entries
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read] }
    end
  end
end
