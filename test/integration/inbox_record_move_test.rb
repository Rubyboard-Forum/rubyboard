require "test_helper"
require_relative "../ops/inbox_record_fixture"

class InboxRecordMoveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @buddy = InboxRecordFixture.rows.find { |row| row["kind"] == "buddy_request" }
    @rule = InboxRecordFixture.rows.find { |row| row["engine"] == "smf20" }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a staged move preserves private copies, receipt, download and mapped identities" do
    owner = create_member(name: "Host", role: "owner")
    visitor = create_member(name: "Author")
    path = package("incoming", InboxRecordFixture.rows)
    preview = BoardMove::Import.new(path, source: "club")
    assert_no_difference %w[Member.count ImportedInboxRecord.count MoveReceipt.count] do
      preview.run
    end
    assert_no_difference %w[MemberContact.count PrivateMessage.count Alert.count] do
      BoardMove::StagedImport.new(path, source: "club").resume!(apply: preview.approval, batch_size: 1)
    end
    assert_equal 7, MoveReceipt.sole.retained("inbox_record")
    account = ->(id) { Member.find(ImportReference.find_by!(original_id: id, kind: "author", source: "club").local_id) }
    first, second, peer = [1, 2, 6].map(&account)
    refute_equal "Author", first.name
    assert_empty archive(visitor)
    assert_empty archive(owner)
    assert_empty archive(peer)
    pass = "correct horse battery staple"
    claim = ArchiveIdentity.find_by!(member: first)
    member = ArchiveIdentity.claim!(claim.issue!(owner, pass), pass, pass)
    assert_equal first.id, member.id
    mine = archive(member)
    assert_equal %w[mybb18 phpbb30 phpbb32 smf21], mine.pluck("engine").sort
    request_row = mine.find { |row| row["kind"] == "buddy_request" }
    assert_equal [peer.id, peer.name, @buddy["fields"]], request_row.values_at("peer_id", "sent_to", "fields")
    rule = ImportedInboxRecord.find_by!(engine: "smf20")
    assert_equal @rule["fields"], rule.fields
    refute_includes rule.fields_before_type_cast, "Volunteers"
    assert_equal @rule["fields"], archive(second).find { |row| row["engine"] == "smf20" }.fetch("fields")
    outgoing = folder("outgoing")
    assert_equal 7, BoardMove::Export.run(outgoing).fetch("inbox_record")
    rows = []
    BoardMove::Package.new(outgoing).each { |row| rows << row if row["type"] == "inbox_record" }
    assert_equal 7, InboxRecordFixture.check!(rows, first.id => "Author", second.id => "Host", peer.id => "Reader")
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_equal [second.id], ImportedInboxRecord.distinct.pluck(:member_id)
    assert_equal 3, BoardMove::Export.run(folder("remaining")).fetch("inbox_record")
  end

  test "only the sender can inspect a pending request, and closing the target removes it" do
    member = create_member(name: "Sender")
    peer = create_member(name: "Recipient")
    record = save_record(@buddy, member, peer)
    get imported_inbox_record_path(record)
    assert_redirected_to new_session_path
    [peer, create_member(name: "Staff", role: "owner")].each do |other|
      reset!
      sign_in(other)
      get conversations_path
      assert_select "a[href=?]", imported_inbox_records_path, count: 0
      get imported_inbox_record_path(record)
      assert_response :not_found
      assert_no_difference "ImportedInboxRecord.count" do
        delete imported_inbox_record_path(record), params: { confirm: "1" }
        assert_response :not_found
      end
    end
    reset!
    sign_in(member)
    get conversations_path
    assert_select "a[href=?]", imported_inbox_records_path, count: 1
    get imported_inbox_record_path(record)
    assert_response :ok
    assert_includes response.body, "Buddy request to Recipient"
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_difference "ImportedInboxRecord.count", -1 do
      AccountClosure.reapply!(peer, confirmation: peer.name)
    end
    assert_empty MemberContact.all
  end

  test "rules stay literal and removal needs confirmation even when other settings are present" do
    reader = create_member(name: "Reader")
    rule = save_record(@rule, reader)
    raw = "<img src='https://example.invalid/x'>"
    php = InboxRecordFixture.rows.first
    php["fields"].merge!("rule_string" => raw, "rule_action" => 88)
    entry = save_record(php, reader)
    sign_in(reader)
    get imported_inbox_records_path
    assert_response :ok
    assert_select "a[href=?]", imported_inbox_record_path(entry)
    get imported_inbox_record_path(entry)
    assert_response :ok
    assert_select ".earlier-inbox img", count: 0
    assert_select "dd", text: raw
    assert_includes response.body, "Unknown code 88"
    get imported_inbox_record_path(rule)
    assert_includes response.body, "a\\u0000b"
    assert_no_difference "ImportedInboxRecord.count" do
      delete imported_inbox_record_path(entry)
      assert_response :unprocessable_content
      assert_select "[role=alert]"
    end
    assert_difference "ImportedInboxRecord.count", -1 do
      delete imported_inbox_record_path(entry), params: { confirm: "1" }
      assert_redirected_to imported_inbox_records_path
    end
    assert_equal rule, ImportedInboxRecord.sole
    assert_equal [rule.fields], archive(reader).pluck("fields")
  end

  test "malformed records, duplicates, unknown participants and guests roll back" do
    invalid = [[@rule, @rule], [@rule.merge("member" => 3)], [@rule.merge("member" => 7)],
      [@buddy.merge("peer" => 3)], [@buddy.merge("peer" => 1)], [@rule.merge("peer" => 2)],
      [@buddy.except("peer")], [@rule.merge("fields" => @rule["fields"].merge("extra" => "x"))],
      [@rule, @buddy.merge("catalog" => @rule["catalog"], "origin_id" => 12)]]
    invalid.each_with_index do |rows, i|
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(package("invalid#{i}", rows), source: "club").run }
    end
    assert_empty Member.all
    assert_empty ImportedInboxRecord.all
    assert_empty MoveReceipt.all
  end

  test "two maximum sized SMF strings survive Rails encryption, personal download and protected history" do
    @rule["fields"].merge!("criteria" => "\x00" * 65_535, "actions" => "\x01" * 65_535)
    member = create_member
    saved = save_record(@rule, member)
    assert_equal @rule["fields"], saved.reload.fields
    assert_equal @rule["fields"], archive(member).sole.fetch("fields")
    history = BoardMove::ProtectedInbox.build(@rule, engine: "mybb18", member: 24, peer: nil,
      owner: "b" * 64, target: nil)
    assert_equal @rule.merge("member" => 24), BoardMove::ProtectedInbox.unpack(history)
    assert_raises(BoardMove::Invalid) { BoardMove::ProtectedInbox.unpack(history.merge("member" => 1)) }
    history["data"]["fields"] = '{"criteria":"!"}'
    assert_raises(BoardMove::Invalid) { BoardMove::ProtectedInbox.unpack(history) }
  end

  test "an old protected copy cannot give an unread live table credit" do
    db = Struct.new(:table_names) do
      def query(*) = Struct.new(:rows).new([[3]])
    end.new(%w[pm_rules privmsgs_rules buddyrequests])
    collector = Struct.new(:engine, :captured) do
      def add(_type, **record)
        captured << record[:table] if record[:inbox_captured]
      end
    end
    { "smf20" => "pm_rules", "phpbb33" => "privmsgs_rules", "mybb18" => "buddyrequests" }.each do |engine, table|
      package = collector.new(engine, [])
      BoardMove::Inventory.native(package, db, inbox_captured: 0)
      assert_empty package.captured
      BoardMove::Inventory.native(package, db, inbox_captured: 2)
      assert_equal [table], package.captured
    end
  end

  private

  def save_record(row, member, peer = nil)
    ImportedInboxRecord.import!(row, source: "club", member_id: member.id, peer_id: peer&.id)
  end

  def archive(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(file.read) do |zip|
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "inbox_record" }
    end
  ensure
    file&.close
  end

  def folder(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def package(name, rows)
    path = folder(name)
    stamp = Time.utc(2020, 7, 18, 8, 41).to_i
    BoardMove::Package.new(path).write("smf21") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "smf21")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 1, name: "Author", time: stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      InboxRecordFixture::PEOPLE.merge(3 => "Visitor").each do |id, user|
        out.add("member", id: id, name: user, time: stamp, signature: "", status: id == 3 ? "guest" : "active")
      end
      rows.each { |row| out.add("inbox_record", **row.except("type")) }
    end
    path
  end
end
