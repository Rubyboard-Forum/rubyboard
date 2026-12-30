require "test_helper"
require_relative "../ops/mail_fixture"

class MailMoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @time = 4.years.ago.to_i
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "independent copies survive approval, export and a second move without a new expiry" do
    path = write_package("old")
    recent = BoardMove::Import.new(path, source: "club")
    recent.run
    assert_equal 4, recent.issues.count { |issue| issue["reason"] == "past retention" }
    assert_raises(BoardMove::Invalid) { retained(path).run(apply: recent.approval) }
    trial = retained(path)
    trial.run
    assert_empty ImportedMessage.all
    assert_empty ImportedRecipient.all
    assert_empty Member.all
    retained(path).run(apply: trial.approval)
    assert_empty PrivateMessage.all
    assert_equal 4, ImportedMessage.count
    assert_equal 7, ImportedRecipient.count
    assert_equal 5, ImportedRecipient.retained.count
    assert_equal 1, ImportedRecipient.retained.where(blind: true).count
    assert_equal 2, ImportedRecipient.retained.where(opened: true).count
    assert_equal 3, ImportedMessage.where(sent_copy: true).count
    assert_equal 4, ImportReference.where(kind: "mail_item").count
    assert Member.none?(&:login_allowed?)
    deadline = ImportedMessage.first.expires_at.to_i
    assert_in_delta 180.days.from_now.to_i, deadline, 2
    path2 = @root.join("second").tap { |dir| dir.mkdir(0o700) }
    assert_equal 4, BoardMove::Export.run(path2).fetch("mail_item")
    ids = %w[Alice Bob Clare Dave].each.with_index(1).to_h { |name, id| [id, Member.find_by!(name: name).id] }
    MailFixture.compare(path2, ids, @time)
    travel 2.weeks do
      check = retained(path2, "second")
      check.run
      retained(path2, "second").run(apply: check.approval)
      assert_equal 8, ImportedMessage.available.count
      assert_equal [deadline], ImportedMessage.all.map { |m| m.expires_at.to_i }.uniq
      assert_equal 10, ImportedRecipient.retained.count
    end
    travel 181.days do
      check = retained(path2, "expired")
      check.run
      assert_equal 4, check.issues.count { |issue| issue["reason"] == "past retention" }
      assert_empty ImportedMessage.available
      expired = @root.join("expired").tap { |dir| dir.mkdir(0o700) }
      assert_equal 0, BoardMove::Export.run(expired)["mail_item"]
    end
  end

  test "rehearsal approval cannot survive a change in retained copies" do
    @time = (180.days.ago + 1.hour).to_i
    path = write_package("close")
    trial = BoardMove::Import.new(path, source: "old")
    trial.run
    assert_empty trial.issues
    travel 2.hours do
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "old").run(apply: trial.approval) }
      assert_raises(BoardMove::Invalid) do
        BoardMove::StagedImport.new(path, source: "old").resume!(apply: trial.approval)
      end
      assert_empty ImportedMessage.all
      assert_empty Member.all
      assert_empty MoveCheckpoint.all
    end
  end

  test "future mail is omitted in both modes and cannot be revived by reusing the rehearsal" do
    @time = 3.days.from_now.to_i
    path = write_package("future")
    %w[recent retained].each do |mode|
      make = -> { BoardMove::Import.new(path, source: "old", message_history: mode) }
      trial = make.call
      trial.run
      assert_equal 4, trial.issues.count { |r| r["reason"] == "future sent date" }
      travel 5.days do
        assert_raises(BoardMove::Invalid) { make.call.run(apply: trial.approval) }
        assert_empty ImportedMessage.all
      end
    end
  end

  test "bad addresses, guests and conflicting mail identifiers roll back the entire import" do
    invalid = [
      ->(rows) { rows.last["recipients"] << rows.last["recipients"].first },
      ->(rows) { rows.last["recipients"].first["blind"] = "0" },
      ->(rows) { rows.last["recipients"].first["member"] = 88 },
      ->(rows) { rows.last["sender"] = 5 },
      ->(rows) { rows.last["recipients"].first["member"] = 5 },
      ->(rows) { rows.last["id"] = 1 },
      ->(rows) { rows.last["recipients"] = [] },
      ->(rows) { rows[2]["sent"] = false }
    ]
    owner = Member.create!(name: "Alice", role: "owner", email: "owner@sample.example", password: SecureRandom.hex(16))
    invalid.each_with_index do |change, i|
      path = write_package("bad#{i}", &change)
      assert_raises(BoardMove::Invalid) { retained(path).run }
      assert_empty ImportedMessage.all
      assert_empty ImportedRecipient.all
      assert_equal [owner], Member.all.to_a
    end
  end

  private

  def retained(path, source = "club")
    BoardMove::Import.new(path, source: source, message_history: "retained")
  end

  def write_package(name)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    package = BoardMove::Package.new(path)
    package.write("smf21") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, "smf21")
        discussion.add("forum", id: 1, name: "Old cameras")
        discussion.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob Clare Dave Guest].each_with_index do |handle, i|
        out.add("member", id: i + 1, name: handle, time: @time, signature: "", status: i == 4 ? "guest" : "active")
      end
      rows = MailFixture.examples(@time)
      yield rows if block_given?
      rows.each { |row| out.add("mail_item", **row) }
    end
    path
  end
end
