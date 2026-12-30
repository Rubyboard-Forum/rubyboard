require "test_helper"

class ContactMoveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @stamp = Time.utc(2020, 7, 18, 8, 41).to_i
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a claimed reader can get their private list without learning who added them" do
    owner = create_member(name: "Host", role: "owner")
    visitor = create_member(name: "Reader")
    path = package("incoming", [[1, 2, nil], [2, 3, @stamp], [3, 1, nil]])
    trial = BoardMove::Import.new(path, source: "club")
    assert_no_difference %w[MemberContact.count MoveReceipt.count Member.count Alert.count PrivateMessage.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_equal 3, MoveReceipt.sole.retained("contact")
    first, second, third = [1, 2, 3].map do |id|
      Member.find(ImportReference.find_by!(source: "club", original_id: id, kind: "author").local_id)
    end
    refute_equal "Reader", first.name
    assert_empty contacts(visitor)
    assert_nil MemberContact.find_by!(member: first, peer: second).created_at
    pass = "correct horse battery staple"
    archive = ArchiveIdentity.find_by!(member: second)
    member = ArchiveIdentity.claim!(archive.issue!(owner, pass), pass, pass)
    assert_equal second.id, member.id
    assert_equal [{ "type" => "contact", "peer_id" => third.id, "name" => third.name,
      "created_at" => Time.at(@stamp).utc.iso8601(6) }], contacts(member)
    refute member.accepts_private_messages?
    refute member.show_online?
    assert_empty Alert.all
    assert_empty PrivateMessage.all
    outgoing = folder("outgoing")
    assert_equal 3, BoardMove::Export.run(outgoing).fetch("contact")
    rows = []
    BoardMove::Package.new(outgoing).each { |row| rows << BoardMove::ContactRecord.validate!(row) if row["type"] == "contact" }
    assert_equal [[first.id, second.id, nil], [second.id, third.id, @stamp], [third.id, first.id, nil]].sort, rows.sort
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_equal [third.id, first.id], MemberContact.sole.values_at(:member_id, :peer_id)
    assert_equal 1, BoardMove::Export.run(folder("after_closure")).fetch("contact")
  end

  test "bad, repeated and guest records roll back the entire move" do
    samples = [[[1, 1, nil]], [[1, 99, nil]], [[1, 2, nil], [1, 2, @stamp]], [[1, 2, 0]],
      [[1, 2, true]], [[1, 2, "2024"]], [[1, 4, nil]], [[4, 2, @stamp]], [[0, 1, nil]]]
    samples.each_with_index do |pairs, index|
      path = package("invalid#{index}", pairs)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "club").run }
    end
    assert_empty MemberContact.all
    assert_empty Member.all
    assert_empty MoveReceipt.all
    assert_empty ImportReference.all
  end

  private

  def contacts(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(file.read) do |zip|
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "contact" }
    end
  ensure
    file&.close
  end

  def folder(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def package(name, pairs)
    path = folder(name)
    BoardMove::Package.new(path).write("smf21") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "smf21")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 1, name: "Reader", time: @stamp, body: "Evening")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Reader Lia Pat Visitor].each_with_index do |user, index|
        out.add("member", id: index + 1, name: user, time: @stamp, signature: "", status: index == 3 ? "guest" : "active")
      end
      pairs.each { |owner, peer, added| out.add("contact", member: owner, peer: peer, added: added) }
    end
    path
  end
end
