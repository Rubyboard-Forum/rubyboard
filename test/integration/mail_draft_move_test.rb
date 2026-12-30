require "test_helper"

class MailDraftMoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @date = 3.days.ago.to_i
    @draft = { id: 11, member: 2, time: @date, subject: "Unsent", body: "Café & cinema\n[b]Thursday[/b]",
      to: [1], bcc: [3], reply_type: "message", reply: 5, imported_until: 4.days.from_now.to_i }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a draft follows the retained incoming copy even when two mail tables share numeric IDs" do
    path = write_package(@draft, @draft.merge(id: 12, reply_type: "mail_item", body: "second"))
    trial = job(path)
    trial.run
    assert_empty trial.issues
    assert_empty ImportedMailDraft.all
    assert_no_difference "AlertMail.count" do
      BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    end
    assert_equal 1, PrivateMessage.count
    assert_equal 1, ImportedMessage.count
    direct, group = ImportedMailDraft.order(:id).to_a
    assert_equal "Bob", direct.member.name
    assert_equal PrivateMessage.sole.id, direct.private_message_id
    cutoff = Time.current
    travel 181.days do
      assert_equal "message", direct.transfer(at: cutoff)["reply_type"]
      assert_equal "mail_item", group.transfer(at: cutoff)["reply_type"]
      assert_nil direct.transfer["reply"]
      assert_nil group.transfer["reply"]
    end
    assert_equal ImportedMessage.sole.id, group.imported_message_id
    assert_nil group.private_message_id
    assert_equal @draft[:imported_until], direct.expires_at.to_i
    assert_equal "Alice", direct.named_recipients["to"].first[:name]
    assert_equal "Clare", direct.named_recipients["bcc"].first[:name]
    assert_equal direct.id, ImportReference.find_by!(kind: "mail_draft", original_id: 11).local_id
    assert_empty ImportedMailDraft.owned_by(Member.find_by!(name: "Clare"))
    returned = directory("result")
    assert_equal 2, BoardMove::Export.run(returned)["mail_draft"]
    second = job(returned, source: "back", history: "retained")
    second.run
    job(returned, source: "back", history: "retained").run(apply: second.approval)
    assert_equal 4, ImportedMailDraft.count
    again = ImportedMailDraft.order(:id).last(2).first
    assert_not_equal direct.member_id, again.member_id
    assert_not_equal direct.private_message_id, again.private_message_id
    assert_equal again.member_id, again.private_message.recipient_id
    assert_equal direct.expires_at, again.expires_at
    assert_equal direct.body, again.body
    travel 5.days do
      assert_empty ImportedMailDraft.available
      assert_equal 0, BoardMove::Export.run(directory("expired"))["mail_draft"]
      assert_difference "ImportedMailDraft.count", -4 do
        PrivateMessage.purge_expired!
      end
    end
  end

  test "recovering encrypted SMF 2.0 drafts never restarts the sender's retention window" do
    freeze_time do
      cutoff = 2.hours.from_now
      dir = write_package(@draft.merge(imported_until: cutoff.to_i), engine: "smf20")
      trial = job(dir, history: "retained")
      trial.run
      job(dir, history: "retained").run(apply: trial.approval)
      saved = ImportedMailDraft.sole
      assert_equal cutoff.to_i, saved.expires_at.to_i
      assert_equal ["Clare"], saved.named_recipients["bcc"].pluck(:name)
      assert_equal "Bob", saved.member.name
      assert_empty ImportedMailDraft.owned_by(Member.find_by!(name: "Clare"))
      assert_equal 1, BoardMove::Export.run(directory("before"))["mail_draft"]
      travel_to(cutoff)
      assert_empty ImportedMailDraft.available
      assert_equal 0, BoardMove::Export.run(directory("after"))["mail_draft"]
    end
  end

  test "a phpBB return respects the protected deadline and its precise incoming letter" do
    freeze_time do
      cutoff = 2.hours.from_now
      dir = write_package(@draft.merge(imported_until: cutoff.to_i), engine: "phpbb33")
      trial = job(dir, history: "retained")
      trial.run
      job(dir, history: "retained").run(apply: trial.approval)
      saved = ImportedMailDraft.sole
      assert_equal cutoff.to_i, saved.expires_at.to_i
      assert_equal "Ordinary message", saved.private_message.body
      assert_equal ["Alice"], saved.named_recipients.fetch("to").pluck(:name)
      assert_equal ["Clare"], saved.named_recipients.fetch("bcc").pluck(:name)
      assert_empty ImportedMailDraft.owned_by(Member.find_by!(name: "Clare"))
      travel_to(cutoff)
      assert_empty ImportedMailDraft.available
    end
  end

  test "the writer cannot link a reply to another member's private copy or an expired letter" do
    path = write_package(@draft.merge(member: 3), @draft.merge(id: 12, member: 3, reply_type: "mail_item"),
      @draft.merge(id: 13, reply: 100))
    trial = job(path)
    trial.run
    assert_equal 3, trial.issues.count { |issue| issue["kind"] == "mail_draft" }
    job(path).run(apply: trial.approval)
    assert_equal 3, ImportedMailDraft.count
    assert ImportedMailDraft.all.none? { |d| d.transfer.key?("reply") }
  end

  test "even retained imports drop expired drafts, respect the short source cutoff and reject stale approval" do
    path = write_package(@draft.merge(imported_until: 2.minutes.from_now.to_i),
      @draft.merge(id: 21, imported_until: 1.hour.ago.to_i), @draft.merge(id: 22, time: 1.day.from_now.to_i))
    trial = job(path, history: "retained")
    trial.run
    assert_equal 2, trial.issues.count { |issue| issue["kind"] == "mail_draft" }
    travel 5.minutes do
      assert_raises(BoardMove::Invalid) { job(path, history: "retained").run(apply: trial.approval) }
      assert_empty ImportedMailDraft.all
      fresh = job(path, history: "retained")
      fresh.run
      assert_equal 3, fresh.issues.count { |issue| issue["kind"] == "mail_draft" }
    end
  end

  test "invalid identity, dates, duplicate IDs and ambiguous addressing roll back the move" do
    [@draft.merge(member: 101), @draft.merge(to: [99]), @draft.merge(to: [3]), @draft.merge(to: [2, 2]),
      @draft.merge(bcc: "3"), @draft.merge(subject: "", body: ""), @draft.merge(body: "x" * 500_001),
      @draft.merge(reply_type: "post"), @draft.except(:reply_type), @draft.merge(imported_until: "today"),
      @draft.merge(body: "bad\0")].each_with_index do |record, i|
      path = write_package(@draft, record.merge(id: 13), name: "bad#{i}")
      assert_raises(BoardMove::Invalid) { job(path).run }
      assert_empty Member.all
      assert_empty ImportedMailDraft.all
    end
  end

  test "duplicate draft IDs fail the rehearsal without leaving any mail" do
    path = write_package(@draft, @draft)
    assert_raises(BoardMove::Invalid) { job(path).run }
    assert_empty Member.all
    assert_empty ImportedMailDraft.all
  end

  private

  def job(path, source: "club", history: "recent")
    BoardMove::Import.new(path, source: source, message_history: history)
  end

  def directory(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def write_package(*drafts, name: "original", engine: "smf21")
    path = directory(name)
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, engine)
        records.add("forum", id: 1, name: "Fixture forum")
        records.add("topic", id: 1, title: "Synthetic topic", pinned: false, locked: false)
        records.add("post", id: 1, author: 1, name: "Alice", time: @date, body: "Synthetic post")
        records.finish
      end
      out.add("section", id: 1, name: "Fixture section", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob Clare].each_with_index do |member, index|
        out.add("member", id: index + 1, name: member, time: @date, signature: "", status: "active")
      end
      drafts.each { |draft| out.add("mail_draft", **draft) }
      out.add("message", id: 5, sender: 1, recipient: 2, time: @date, body: "Ordinary message", read: true)
      out.add("mail_item", id: 5, sender: 1, sent: true, recipients: [
        { member: 2, blind: true, kept: true, read: true }, { member: 3, blind: false, kept: false, read: false }
      ], time: @date, subject: "Fixture envelope", body: "Retained envelope")
    end
    path
  end
end
