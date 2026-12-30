require "test_helper"

class ImportedMailDraftDiscardTest < ActionDispatch::IntegrationTest
  setup do
    @writer = create_member(name: "Writer")
    @reader = create_member(name: "Reader")
    @blind = create_member(name: "BlindCopy")
    @owner = create_member(name: "Host", role: "owner")
    @draft = draft_for(@writer, "Private old writing", at: 2.days.ago)
  end

  test "the writer confirms discard and returns to their draft list without sending anything" do
    20.times { |index| draft_for(@writer, "Keep draft #{index}") }
    other = draft_for(@reader, "Reader's private writing")
    sign_in(@writer)
    get imported_mail_drafts_path(page: 2)
    path = imported_mail_draft_path(@draft, page: 2)
    assert_select "a[href=?]", path
    get path
    assert_response :ok
    assert_select "details.panel summary", "Discard this unsent draft"
    assert_select "input[name=confirm][required]"
    assert_select "form[action=?]", path
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_includes downloaded_data, @draft.body

    assert_no_difference ["ImportedMailDraft.count", "PrivateMessage.count", "ImportedMessage.count", "AlertMail.count", "ActionMailer::Base.deliveries.size"] do
      delete path
    end
    assert_response :unprocessable_content
    assert_select "details[open] [role=alert]", "Confirm that you want to delete this draft."
    assert_includes response.body, @draft.body
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_no_difference ["PrivateMessage.count", "ImportedMessage.count", "AlertMail.count", "ActionMailer::Base.deliveries.size"] do
      assert_difference "ImportedMailDraft.count", -1 do
        delete path, params: { confirm: "1" }
      end
    end
    assert_redirected_to imported_mail_drafts_path(page: 2)
    follow_redirect!
    assert_response :ok
    assert_includes flash[:notice], "Unsent draft deleted."
    refute_includes response.body, @draft.subject
    assert ImportedMailDraft.exists?(other.id)
    assert_equal 20, ImportedMailDraft.owned_by(@writer).count
    get path
    assert_response :not_found
    delete path, params: { confirm: "1" }
    assert_response :not_found
    get new_conversation_path(draft_id: @draft.id)
    assert_response :not_found
    refute_includes downloaded_data, @draft.body
    forum = Category.create!(name: "Community").forums.create!(name: "Hall", access_mode: "public")
    forum.start_topic(@owner, "Club news", "Hello")
    Dir.mktmpdir("draft-discard-test") do |dir|
      output = Pathname.new(dir).realpath
      records = BoardMove::Export.run(output)
      assert_equal 21, records["mail_draft"]
      drafts = []
      BoardMove::Package.new(output).each { |row| drafts << row if row["type"] == "mail_draft" }
      refute drafts.any? { |row| row["id"] == @draft.id || row["body"] == @draft.body }
      assert drafts.any? { |row| row["id"] == other.id }
    end
  end

  test "a guest, addressed participants and a board owner cannot discard or inspect someone else's draft" do
    assert_no_difference "ImportedMailDraft.count" do
      delete imported_mail_draft_path(@draft), params: { confirm: "1" }
      assert_redirected_to new_session_path
      [@reader, @blind, @owner].each do |member|
        sign_in(member)
        delete imported_mail_draft_path(@draft), params: { confirm: "1" }
        assert_response :not_found
        refute_includes response.body, @draft.body
        refute_includes response.body, @draft.subject
        delete session_path
      end
    end
  end

  test "an expired draft cannot be removed through an older confirmation" do
    sign_in(@writer)
    get imported_mail_draft_path(@draft)
    assert_response :ok
    travel_to(@draft.expires_at + 1.second) do
      sign_in(@writer)
      assert_no_difference "ImportedMailDraft.count" do
        delete imported_mail_draft_path(@draft), params: { confirm: "1" }
      end
      assert_response :not_found
      refute_includes response.body, @draft.body
      refute_includes downloaded_data, @draft.body
    end
  end

  test "Spanish readers can discard private writing even while posting is paused" do
    @writer.update!(locale: "es-ES")
    BoardSetting.current.update!(read_only: true)
    sign_in(@writer)
    get imported_mail_draft_path(@draft)
    assert_select "a[href=?]", new_conversation_path(draft_id: @draft.id), count: 0
    assert_select "summary", "Descartar este borrador sin enviar"
    assert_select "input[type=submit][value=?]", "Eliminar borrador"
    delete imported_mail_draft_path(@draft), params: { confirm: "1" }
    assert_redirected_to imported_mail_drafts_path
    assert_equal "Borrador sin enviar eliminado.", flash[:notice]
    assert_not ImportedMailDraft.exists?(@draft.id)
  end

  private

  def draft_for(member, text, at: Time.current)
    ImportedMailDraft.create!(member: member, subject: text, body: text,
      addresses: JSON.generate(to: [@reader.id], bcc: [@blind.id]), created_at: at, expires_at: 4.days.from_now)
  end

  def downloaded_data
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      return zip.find_entry("data.jsonl").get_input_stream.read
    end
  end
end
