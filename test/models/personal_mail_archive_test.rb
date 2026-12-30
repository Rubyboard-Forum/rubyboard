require "test_helper"

class PersonalMailArchiveTest < ActiveSupport::TestCase
  setup do
    @writer = create_member(name: "Writer")
    @reader = Member.create!(name: "Unclaimed", suspended_at: Time.current)
    @direct = create_member(name: "Named")
    @other = create_member(name: "Unlisted")
    @outbox = ImportedMailFolder.create!(member: @writer, name: "Sent reels")
    @self_copy = ImportedMailFolder.create!(member: @writer, name: "My delivery")
    @inbox = ImportedMailFolder.create!(member: @reader, name: "Camera club")
    @private = ImportedMailFolder.create!(member: @other, name: "Unrelated label")
  end

  test "self delivery keeps separate labels and status while sent headers exclude group members" do
    letter = make_letter
    rows = download(@writer, exclude: ["Unclaimed", "Unlisted", "Unrelated label", "Camera club"])
    row = rows.sole
    assert_equal [{ "id" => @direct.id, "name" => "Named", "blind" => true }], row["addresses"]
    assert_equal [{ "name" => "Old group", "blind" => true }], row["groups"]
    assert_equal [true, true, true, false], row.values_at("sent", "via_group", "replied", "read")
    assert_equal ["Sent reels"], row["sent_labels"]
    assert_equal ["My delivery"], row["labels"]
    assert_equal letter.addresses_for(@writer).as_json, row["addresses"]
    assert_equal letter.group_addresses_for(@writer).as_json, row["groups"]
    assert_equal({ sent: row["sent_labels"], received: row["labels"] }, letter.labels_for(@writer))
    assert_empty download(@direct)
  end

  test "a verified offline export includes only the retained incoming copy even before an account claim" do
    letter = make_letter
    assert_not @reader.login_allowed?
    assert_empty ImportedMessage.mailbox(@reader)
    row = download(@reader, exclude: ["Old group", "Named", "Unlisted", "Unrelated label", "Sent reels", "My delivery"]).sole
    assert_equal [{ "id" => @reader.id, "name" => "Unclaimed", "via_group" => true }], row["addresses"]
    assert_equal [true, false, false, true], row.values_at("read", "inbox", "sent", "via_group")
    assert_equal ["Camera club"], row["labels"]
    refute row.key?("groups")
    refute row.key?("sent_labels")
    assert_equal letter.addresses_for(@reader).as_json, row["addresses"]
    assert_equal({ sent: [], received: ["Camera club"] }, letter.labels_for(@reader))
    assert_empty letter.group_addresses_for(@reader)
    travel 2.days do
      assert_empty download(@reader)
      assert_empty download(@writer)
    end
  end

  test "one ZIP batch reads delivery details and folders only for the downloader" do
    8.times { make_letter }
    [@reader, @writer, @other].each do |owner|
      ImportedMailFolder.create!(member: owner, declared: true, name: "Empty folder #{owner.id}")
    end
    [@reader, @writer].each do |member|
      queries = 0
      file_queries = 0
      draft_queries = 0
      folder_queries = 0
      loads = Hash.new(0)
      sql = lambda do |*args|
        name = args.last[:name].to_s
        if name.start_with?("ImportedMailDraft")
          draft_queries += 1
        elsif name.start_with?("ImportedMailFile")
          file_queries += 1
        elsif name.start_with?("ImportedMailFolder")
          folder_queries += 1
        elsif name.start_with?("ImportedMail", "ImportedRecipient", "ImportedMessage")
          queries += 1
        end
      end
      loaded = lambda do |*args|
        event = args.last
        loads[event[:class_name]] += event[:record_count]
      end
      ActiveSupport::Notifications.subscribed(loaded, "instantiation.active_record") do
        ActiveSupport::Notifications.subscribed(sql, "sql.active_record") do
          assert_equal 8, download(member, exclude: ["Empty folder #{@other.id}"]).size
        end
      end
      assert_operator queries, :<=, 5
      assert_equal 2, folder_queries # One declaration batch and one preload for all visible filings.
      assert_equal 1, draft_queries # No drafts in this fixture, regardless of mailbox size.
      assert_operator file_queries, :<=, 2 # ZIP entries, then JSON metadata, independent of letter count.
      assert_equal 8, loads["ImportedRecipient"]
      folders = member == @writer ? 2 : 1
      assert_equal folders + 1, loads["ImportedMailFolder"]
      assert_equal 8 * folders, loads["ImportedMailFiling"]
    end
  end

  private

  def make_letter
    letter = ImportedMessage.create!(sender: @writer, sent_copy: true, body: "Old film", expires_at: 1.day.from_now)
    letter.address_groups.create!(name: "Old group", blind: true)
    letter.recipients.create!(member: @writer, kept: true, blind: true, opened: false, via_group: true, replied: true)
    letter.recipients.create!(member: @reader, kept: true, blind: true, opened: true, via_group: true, inbox: false)
    letter.recipients.create!(member: @other, kept: true, blind: true, opened: false, via_group: true)
    letter.recipients.create!(member: @direct, kept: false, blind: true, opened: false)
    [@outbox, @self_copy, @inbox, @private].each do |folder|
      letter.filings.create!(imported_mail_folder: folder, sent: folder == @outbox)
    end
    letter
  end

  def download(member, exclude: [])
    io = PersonalArchive.new(member).build
    Zip::File.open_buffer(io.read) do |zip|
      data = zip.read("data.jsonl")
      writing = zip.read("My writing.txt")
      exclude.each do |name|
        assert_not_includes data, name
        assert_not_includes writing, name
      end
      return data.lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "imported_mail" }
    end
  ensure
    io&.close
  end
end
