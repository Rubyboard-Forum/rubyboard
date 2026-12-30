require "test_helper"
require_relative "../ops/mail_fixture"

class MailThreadsMoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @time = 3.days.ago.to_i
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "an earlier envelope, overlapping IDs, and a single remaining direct copy survive a return" do
    path = write_package
    trial = move(path)
    trial.run
    assert_empty MailThreadLink.all
    move(path).run(apply: trial.approval)
    assert_equal 2, MoveReceipt.sole.retained("mail_thread")
    first = PrivateMessage.sole
    assert_equal 7, first.source_details.dig("fields", "message_edit_user")
    assert_equal 1, first.source_details.dig("fields", "enable_sig")
    assert_equal "abcde123", first.source_details.dig("fields", "bbcode_uid")
    assert_not_includes first.source_details_before_type_cast, "Proofreading"
    envelope = ImportedMessage.order(:id).first
    assert_equal 4, envelope.source_details.dig("fields", "icon")
    assert_equal 0, envelope.source_details.dig("fields", "smilieoff")
    other = ImportedMessage.order(:id).last
    assert_equal "PrivateEdit <old> &amp; Ñ", other.source_details.dig("fields", "from_name")
    assert_not_includes other.source_details_before_type_cast, "PrivateEdit"
    first.update!(sender_removed_at: Time.current)
    again = @root.join("return").tap { |dir| dir.mkdir(0o700) }
    counts = BoardMove::Export.run(again)
    assert_equal 2, counts["mail_thread"]
    assert_equal 0, counts["message"]
    package = BoardMove::Package.new(again)
    letters = {}
    package.each { |row| letters[row.values_at("type", "id")] = row if row["type"] == "mail_item" }
    edges = package.mail_threads.to_h { |child, head| [letters.fetch(child)["body"], letters.fetch(head)["body"]] }
    assert_equal ["Private café & film 1"], edges.values.uniq
    assert_equal ["First direct", "Private café & film 2"].sort, edges.keys.sort
    survivor = letters.values.detect { |row| row["body"] == "First direct" }
    assert_equal first.source_details, survivor.fetch("details")
    assert_not survivor.fetch("sent")
    [envelope, other].each do |item|
      assert_equal item.source_details, letters.values.find { |row| row["body"] == item.body }.fetch("details")
    end
    trial = move(again, "again")
    trial.run
    move(again, "again").run(apply: trial.approval)
    assert_equal 4, MailThreadLink.count
    assert_equal 2, MoveReceipt.find_by!(source: "again").retained("mail_thread")
  end

  test "a removed root cannot be exported or add a new expiry" do
    path = write_package
    trial = move(path)
    trial.run
    move(path).run(apply: trial.approval)
    root = ImportedMessage.order(:id).first
    travel_to root.expires_at + 1.second do
      again = @root.join("return").tap { |dir| dir.mkdir(0o700) }
      counts = BoardMove::Export.run(again)
      assert_equal 0, counts["mail_thread"]
      assert_equal 1, counts["message"]
      assert_equal 1, counts["mail_item"]
    end
  end

  test "excluded roots are reconciled on the receipt" do
    path = write_package(root_time: 1.year.ago.to_i)
    trial = move(path)
    trial.run
    assert_equal 2, trial.issues.count { |issue| issue["kind"] == "mail_thread" }
    move(path).run(apply: trial.approval)
    assert_equal 2, MoveReceipt.sole.outcomes.dig("mail_thread", "skipped")
    assert_empty MailThreadLink.all
  end

  test "invalid, repeated and chained links never create letters" do
    changes = [
      { root: 99 }, { root_type: "member" }, { root: 1.0 }, { root_type: "message" },
      { root: 2 }, { label: "unknown" }
    ]
    changes.each_with_index do |fields, index|
      path = write_package(name: index.to_s, override: fields)
      assert_raises(BoardMove::Invalid) { move(path).run }
      assert_empty ImportedMessage.all
      assert_empty PrivateMessage.all
    end
    path = write_package(name: "duplicate", duplicate: true)
    assert_raises(BoardMove::Invalid) { move(path).run }
    path = write_package(name: "later", root_time: @time + 10)
    assert_raises(BoardMove::Invalid) { move(path).run }
  end

  private

  def move(path, source = "camera")
    BoardMove::Import.new(path, source: source)
  end

  def write_package(name: "first", root_time: @time, override: {}, duplicate: false)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, "phpbb33")
        discussion.add("forum", id: 1, name: "Old cameras")
        discussion.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob Clare Dave].each_with_index do |handle, i|
        out.add("member", id: i + 1, name: handle, time: @time, signature: "", status: "active")
      end
      link = { letter_type: "message", letter: 1, root_type: "mail_item", root: 1 }.merge(override)
      out.add("mail_thread", **link)
      out.add("mail_thread", **link) if duplicate
      out.add("mail_thread", letter_type: "mail_item", letter: 2, root_type: "mail_item", root: 1)
      out.add("message", id: 1, sender: 2, recipient: 1, time: @time + 1, body: "First direct", read: false,
        details: { engine: "phpbb33", fields: { message_edit_user: 7, message_edit_reason: "Proofreading",
          enable_bbcode: 1, enable_magic_url: 0, enable_sig: 1, enable_smilies: 1, bbcode_uid: "abcde123" } })
      first, second = MailFixture.examples(@time)
      first["time"] = root_time
      first["imported_until"] = 1.hour.from_now.to_i if root_time == @time
      first["details"] = { "engine" => "mybb18", "fields" => { "icon" => 4, "smilieoff" => 0, "includesig" => 1 } }
      second["details"] = { "engine" => "smf21", "fields" => { "from_name" => "PrivateEdit <old> &amp; Ñ" } }
      out.add("mail_item", **first)
      out.add("mail_item", **second)
    end
    path
  end
end
