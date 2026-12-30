require "test_helper"
require "zip"

class LegacyMessageSubjectsTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Reader")
    @peer = create_member(name: "Peer")
    @owner = create_member(name: "Owner", role: "owner")
  end

  test "subject stays encrypted, private, escaped, and included only in participants' current archives" do
    subject = "Original café & <script>"
    message = PrivateMessage.create!(sender: @peer, recipient: @reader, body: "Private body", subject: subject,
      submission_key: SecureRandom.hex(16))
    assert_equal subject, message.reload.subject
    assert_not_includes message.subject_before_type_cast, "Original café"
    assert_not_includes message.subject_before_type_cast, "script"
    expired = PrivateMessage.create!(sender: @reader, recipient: @peer, body: "Expired message", subject: "Expired subject",
      submission_key: SecureRandom.hex(16), created_at: 181.days.ago)
    PrivateMessage.create!(sender: @owner, recipient: @peer, body: "Other body", subject: "Unrelated subject",
      submission_key: SecureRandom.hex(16))
    get conversation_path(@peer)
    assert_redirected_to new_session_path
    sign_in(@owner)
    get conversations_path
    assert_not_includes response.body, "Original café"
    get conversation_path(@reader)
    assert_response :not_found
    delete session_path
    sign_in(@reader)
    get conversations_path
    assert_select "p.private-subject", text: subject
    assert_not_includes response.body, "Expired subject"
    assert_not_includes response.body, "Unrelated subject"
    get conversation_path(@peer)
    assert_select "p.private-subject", text: subject
    assert_includes response.body, "&lt;script&gt;"
    assert_not_includes response.body, "Expired subject"
    put conversation_ignore_path(@peer)
    get conversations_path
    assert_select "p.private-subject", count: 0
    get conversation_path(@peer)
    assert_select "p.private-subject", count: 0
    get conversation_path(@peer, show_once: 1)
    assert_select "p.private-subject", text: subject
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      rows = zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "message" }
      assert_equal [message.id], rows.pluck("id")
      assert_equal subject, rows.sole["subject"]
      writing = zip.read("My writing.txt").force_encoding("UTF-8")
      assert_includes writing, subject
      refute_match(/Expired subject|Unrelated subject/, writing)
    end
    assert PrivateMessage.exists?(expired.id)
    delete session_path
    sign_in(@peer)
    get conversation_path(@reader)
    assert_select "p.private-subject", text: subject
  end

  test "old and invalid subject metadata leave the eligible message intact" do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      stamp = Time.current.to_i
      package = BoardMove::Package.new(root)
      package.write("rubyboard") do |out|
        BoardTransfer.new_file(package.discussions) do |file|
          discussion = BoardTransfer::Writer.new(file, "rubyboard")
          discussion.add("forum", id: 1, name: "Private forum")
          discussion.add("topic", id: 1, title: "A topic", pinned: false, locked: false)
          discussion.add("post", id: 1, author: 1, name: "Author", body: "A post", time: stamp)
          discussion.finish
        end
        out.add("section", id: 1, name: "Club", position: 1)
        out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
        ["Author", "Recipient"].each_with_index do |name, index|
          out.add("member", id: index + 1, name: name, time: stamp, signature: "", status: "active")
        end
        base = { sender: 1, recipient: 2, time: stamp, read: false }
        out.add("message", **base, id: 1, body: "Old package without subject")
        out.add("message", **base, id: 2, body: "Control characters", subject: "private\nsubject")
        out.add("message", **base, id: 3, body: "Long subject", subject: "x" * 256)
        out.add("message", **base, id: 4, body: "Invalid type", subject: ["array"])
        out.add("message", **base, id: 5, body: "Valid subject", subject: "x" * 255)
        out.add("message", **base.merge(time: 181.days.ago.to_i), id: 6, body: "Past retention", subject: "Expired")
      end
      trial = BoardMove::Import.new(root, source: "legacy-subjects")
      assert_no_difference "PrivateMessage.count" do
        trial.run
      end
      assert_equal 3, trial.issues.count { |issue| issue["kind"] == "message_subject" }
      assert_not_includes trial.issues.to_json, "private\\nsubject"
      job = BoardMove::Import.new(root, source: "legacy-subjects")
      assert_difference "PrivateMessage.count", 5 do
        job.run(apply: trial.approval)
      end
      assert_equal [nil, nil, nil, nil, "x" * 255], PrivateMessage.order(:id).map(&:subject)
      refute_includes PrivateMessage.all.map(&:body), "Past retention"
      assert_equal 4, MoveReceipt.find_by!(source: "legacy-subjects").exceptions
    end
  end
end
