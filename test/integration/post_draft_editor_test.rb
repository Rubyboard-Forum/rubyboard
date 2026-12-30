require "test_helper"

class PostDraftEditorTest < ActionDispatch::IntegrationTest
  setup do
    @writer = create_member(name: "June")
    @staff = create_member(name: "MainOffice", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "Photography")
    @topic = @forum.start_topic(@staff, "Our outing", "Where should we go?")
    @original = original(@forum)
    @reply = original(@topic, subject: "Re: Our outing", body: "Bring [b]film[/b].")
    @file = DraftFile.hold!(draft: @original, name: "Autumn <leaves>.txt", bytes: "Saved privately".b)
    @file.update!(released_at: Time.current)
    @held = DraftFile.hold!(draft: @original, name: "To check.txt", bytes: "Waiting for review".b)
    @url = download_draft_path(@original, file_id: @file.id)
    sign_in(@writer)
  end

  test "an original stays private and can be copied into an empty editor without attaching any files" do
    another = original(@forum, subject: "A different trip")
    get drafts_path
    assert_select "a[href=?]", draft_path(@original), count: 1
    assert_select "a[href=?]", draft_path(another), count: 1
    assert_equal "no-store", response.headers.fetch("Cache-Control")
    get new_forum_topic_path(@forum)
    assert_not_includes response.body, "Autumn outing"
    get draft_path(@original)
    assert_response :ok
    assert_select "a[download][href=?] bdi", @url, text: @file.name
    assert_select ".private-body b", 0
    assert_includes response.body, "&lt;b&gt;red&lt;/b&gt;"
    assert_not_includes response.body, @held.name
    get @url
    assert_response :ok
    assert_equal "Saved privately", response.body
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_includes response.headers["Content-Disposition"], "attachment-#{@file.id}.bin"
    assert_equal "application/octet-stream", response.media_type
    get download_draft_path(@original, file_id: @held.id)
    assert_response :not_found
    get download_draft_path(another, file_id: @file.id)
    assert_response :not_found

    assert_no_difference "Post.count" do
      resume(@original)
      assert_redirected_to new_forum_topic_path(@forum)
      follow_redirect!
      assert_select "#title[value=?]", @original.subject
      assert_select "textarea#body", text: @original.body
    end
    copy = Draft.working.sole
    assert_not_equal @original.submission_key, copy.submission_key
    assert_equal @original.markup, copy.markup
    assert_empty copy.draft_files
    data = { body_title: @original.subject, body: "Final version", markup: copy.markup,
      submission_key: copy.submission_key, draft_version: copy.version }
    post forum_topics_path(@forum), params: data.merge(intent: "save"), as: :json
    assert_response :ok
    data[:draft_version] = response.parsed_body.fetch("version")
    assert_no_difference "Draft.count" do
      resume(another)
      assert_redirected_to drafts_path
      get draft_path(another)
      assert_select "form[action=?]", resume_draft_path(another), count: 0
      assert_equal "Final version", copy.reload.body
    end
    post forum_topics_path(@forum), params: data.merge(intent: "preview")
    assert_response :success
    assert_difference({ "Post.count" => 1, "Topic.count" => 1, "Draft.working.count" => -1 }) do
      post forum_topics_path(@forum), params: data
      assert_redirected_to Topic.last
    end
    assert_equal "Final version", Post.last.body
    assert_equal 3, Draft.originals.count
    assert_equal "The leaves are <b>red</b>.", @original.reload.body
    assert_equal 2, @original.draft_files.count
    get topic_path(Topic.last)
    assert_not_includes response.body, "Autumn &lt;leaves&gt;"
  end

  test "stale requests, locked topics and oversize originals cannot replace active writing" do
    long = original(@forum, body: "y" * 10_010)
    assert_no_difference "Draft.count" do
      get draft_path(long)
      assert_includes response.body, long.body
      assert_select "form[action=?]", resume_draft_path(long), count: 0
      resume(long)
      assert_redirected_to drafts_path
      @topic.update!(locked: true)
      get draft_path(@reply)
      assert_select "form[action=?]", resume_draft_path(@reply), count: 0
      resume(@reply)
      assert_redirected_to drafts_path
      @topic.update!(locked: false)
      post resume_draft_path(@reply), params: { draft_version: "old" }
      assert_redirected_to drafts_path
      delete draft_path(@original), params: { draft_version: "old" }
      assert_redirected_to drafts_path
    end
    resume(@reply)
    assert_redirected_to topic_path(@topic, anchor: "reply")
    follow_redirect!
    assert_select "#body", text: @reply.body
    copy = Draft.working.sole
    assert_equal @topic, copy.destination
    delete draft_path(@reply), params: { draft_version: @reply.version }
    assert_equal @reply.body, copy.reload.body
    delete draft_path(@original), params: { draft_version: @original.version }
    assert_empty DraftFile.all
  end

  test "staff and guests cannot use another member's originals or files" do
    guest = open_session
    guest.get @url
    guest.assert_redirected_to new_session_path
    guest.sign_in(@staff)
    guest.get drafts_path
    assert_not_includes guest.response.body, @original.subject
    guest.get draft_path(@original)
    guest.assert_response :not_found
    guest.get @url
    guest.assert_response :not_found
    guest.post resume_draft_path(@original), params: { draft_version: @original.version }
    guest.assert_response :not_found
    guest.delete draft_path(@original), params: { draft_version: @original.version }
    guest.assert_response :not_found
    assert_equal 2, Draft.count
    @forum.update!(access_mode: "staff")
    assert_hidden
    assert_not_includes download.fetch("data.jsonl"), @reply.body
  end

  test "personal data contains reviewed files and source text while available and obeys expiry" do
    @original.update!(expires_at: 5.minutes.from_now)
    zip = download
    rows = zip.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }
    record = rows.select { |row| row["type"] == "draft_file" }.sole
    assert_equal @original.id, record.fetch("draft_id")
    assert_equal @file.name, record.fetch("name")
    assert_equal @file.sha256, record.fetch("sha256")
    assert_equal "Saved privately", zip.fetch("draft-files/#{@file.id}.bin")
    assert_includes zip.fetch("My writing.txt"), @original.body
    assert_not_includes zip.fetch("data.jsonl"), @held.name
    assert_not_includes zip.fetch("data.jsonl"), @original.submission_key
    travel 6.minutes do
      assert_hidden
      PrivateMessage.purge_expired!
      assert_equal @reply, Draft.sole
      assert_empty DraftFile.all
    end
  end

  test "a damaged download does not stop the rest of the archive" do
    DraftFile.where(id: @file.id).update_all(byte_size: 1)
    get @url
    assert_response :not_found
    zip = download
    assert_empty zip.keys.grep(%r{\Adraft-files/})
    row = zip.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }.find { |entry| entry["type"] == "draft_file" }
    assert_equal false, row.fetch("included")
    assert_includes zip.fetch("My writing.txt"), @original.body
  end

  private

  def original(destination, subject: "Autumn outing", body: "The leaves are <b>red</b>.")
    Draft.create!(member: @writer, destination: destination, imported: true, submission_key: SecureRandom.uuid,
      version: SecureRandom.hex(16), subject: subject, body: body, markup: "bbcode")
  end

  def resume(draft)
    post resume_draft_path(draft), params: { draft_version: draft.version }
  end

  def assert_hidden
    get drafts_path
    assert_not_includes response.body, @original.subject
    get draft_path(@original)
    assert_response :not_found
    get @url
    assert_response :not_found
    post resume_draft_path(@original), params: { draft_version: @original.version }
    assert_response :not_found
    zip = download
    assert_not_includes zip.fetch("data.jsonl"), @original.subject
    assert_empty zip.keys.grep(%r{\Adraft-files/})
  end

  def download
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :ok
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read] }
    end
  end
end
