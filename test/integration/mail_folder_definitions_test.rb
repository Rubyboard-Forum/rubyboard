require "test_helper"

class MailFolderDefinitionsTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @owner = create_member(name: "MainHost", role: "owner")
    @stamp = 2.days.ago.to_i
    @letter = { id: 1, sender: 1, sent: true, subject: "Retained letter", body: "Earlier conversations remain available",
      time: @stamp, sent_labels: ["Shared"], recipients: [
        { member: 2, kept: true, blind: false, read: false, labels: ["Shared", "Inferred"] }
      ] }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "explicit and inferred folders unify in either record order, even after skipped old mail" do
    # Alice's declared folder comes before the letter; Bob's after it. The
    # identical names retain distinct ownership and the same filing labels.
    path = package("incoming", [folder(1, "Shared"), folder(2, "Private <empty>"),
      ["mail_item", @letter], folder(2, "Shared"), folder(3, "No letters"), folder(2, "Past mail"),
      ["mail_item", @letter.merge(id: 2, time: 200.days.ago.to_i, sent: false, sent_labels: nil,
        recipients: [{ member: 2, kept: true, blind: false, read: false, labels: ["Past mail"] }]).compact]])
    import(path, "club", staged: true)
    assert_equal 1, ImportedMessage.count
    assert_equal 5, MoveReceipt.sole.retained("mail_folder")
    assert_equal 6, ImportedMailFolder.count
    assert_equal 5, ImportedMailFolder.where(declared: true).count
    alice, bob, clara = [1, 2, 3].map { |id| mapped_member("club", id) }
    alice_label = mailbox_folder(alice, "Shared")
    bob_label = mailbox_folder(bob, "Shared")
    assert_not_equal alice_label.id, bob_label.id
    assert alice_label.declared?
    assert bob_label.declared?
    assert_equal 1, alice_label.filings.count
    assert_equal 1, bob_label.filings.count
    assert_not mailbox_folder(bob, "Inferred").declared?
    assert_empty mailbox_folder(bob, "Past mail").filings
    assert_empty mailbox_folder(clara, "No letters").filings
    assert_empty ImportedMailFolder.visible_to(clara)
    assert_not_includes bob_label.name_before_type_cast, "Shared"

    # Operator export and a second package retain empty definitions and the
    # original filing distinction without inventing inferred definitions.
    outgoing = directory("outgoing")
    counts = BoardMove::Export.run(outgoing)
    assert_equal 5, counts["mail_folder"]
    assert_equal 1, counts["mail_item"]
    records = mail_records(outgoing)
    assert_equal [[alice.id, "Shared"], [bob.id, "Private <empty>"], [bob.id, "Shared"],
      [bob.id, "Past mail"], [clara.id, "No letters"]].sort, records.select { |row| row["type"] == "mail_folder" }.map { |row| row.values_at("member", "name") }.sort
    letter = records.find { |row| row["type"] == "mail_item" }
    assert_equal ["Shared"], letter["sent_labels"]
    assert_equal ["Shared", "Inferred"], letter.fetch("recipients").sole.fetch("labels")
    import(outgoing, "second")
    second_bob = mapped_member("second", bob.id)
    assert_equal ["Past mail", "Private <empty>", "Shared"], folder_names(second_bob)
    assert_equal 1, mailbox_folder(second_bob, "Shared").filings.count
    assert_not mailbox_folder(second_bob, "Inferred").declared?
    assert_equal 10, ImportedMailFolder.where(declared: true).count

    # A member with precisely zero letters can find their folder and its
    # empty state from the regular messages navigation. Other owners cannot.
    clara = claim(clara)
    enter(clara)
    get conversations_path
    assert_response :success
    assert_select "a[href=?]", imported_messages_path, text: "Imported mail"
    get imported_messages_path
    assert_response :success
    assert_select "select[name=label] option", text: "No letters"
    assert_select ".imported-letter", count: 0
    assert_includes response.body, "No messages in this folder."
    get imported_messages_path(label: mailbox_folder(clara, "No letters").id)
    assert_response :success
    assert_select "option[selected]", text: "No letters"
    assert_select ".panel h2", text: "No letters"
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_not_includes response.body, "Private &lt;empty&gt;"
    get imported_messages_path(label: bob_label.id)
    assert_response :not_found
    assert_not_includes response.body, "Shared"
    assert_equal [{ "type" => "mail_folder", "name" => "No letters" }], personal_folders(clara)
    delete session_path

    bob = claim(bob)
    enter(bob)
    get imported_messages_path(label: mailbox_folder(bob, "Private <empty>").id)
    assert_response :success
    assert_select "option[selected]", text: "Private <empty>"
    assert_includes response.body, "Private &lt;empty&gt;"
    assert_select ".imported-letter", count: 0
    get imported_messages_path(label: bob_label.id)
    assert_response :success
    assert_includes response.body, "Retained letter"
    get imported_messages_path(label: alice_label.id)
    assert_response :not_found
    assert_equal ["Past mail", "Private <empty>", "Shared"], personal_folders(bob).pluck("name").sort
    delete session_path
    sign_in(@owner)
    get imported_messages_path(label: bob_label.id)
    assert_response :not_found
    assert_empty personal_folders(@owner)
  end

  test "only the mailbox owner can remove a declared folder with no filings" do
    path = package("removal", [folder(2, "Old prints"), folder(2, "Shared"), ["mail_item", @letter]])
    import(path, "club")
    bob = claim(mapped_member("club", 2))
    empty = mailbox_folder(bob, "Old prints")
    filed = mailbox_folder(bob, "Shared")
    sign_in(@owner)
    delete imported_mail_folder_path(empty)
    assert_response :not_found
    delete session_path
    enter(bob)
    get imported_messages_path(label: filed.id, folder: "sent")
    assert_response :success
    assert_select "form[action=?]", imported_mail_folder_path(filed), count: 0
    delete imported_mail_folder_path(filed)
    assert_response :not_found
    assert_equal 1, filed.filings.count
    get imported_messages_path(label: empty.id)
    assert_select "form[action=?] button", imported_mail_folder_path(empty), text: "Delete folder"
    assert_difference "ImportedMailFolder.count", -1 do
      delete imported_mail_folder_path(empty)
      assert_redirected_to conversations_path
    end
    assert_equal ["Shared"], personal_folders(bob).pluck("name")
    get imported_messages_path(label: empty.id)
    assert_response :not_found
    assert_equal 1, ImportedMessage.count
  end

  test "an empty folder with expired filings becomes removable after cleanup" do
    import(package("expires", [folder(2, "Shared"), ["mail_item", @letter]]), "club")
    bob = claim(mapped_member("club", 2))
    folder = mailbox_folder(bob, "Shared")
    travel 181.days do
      enter(bob)
      get imported_messages_path(label: folder.id)
      assert_includes response.body, "after the next mail cleanup"
      assert_select "form[action=?]", imported_mail_folder_path(folder), count: 0
      delete imported_mail_folder_path(folder)
      assert_response :not_found
      assert_equal 1, ImportedMessage.purge_expired!(Time.current)
      get imported_messages_path(label: folder.id)
      assert_select "form[action=?] button", imported_mail_folder_path(folder), text: "Delete folder"
    end
  end

  test "declared folder definitions survive copy deletion and normal expiry but account closure removes them" do
    path = package("retention", [folder(2, "Shared"), folder(2, "Empty survives"), ["mail_item", @letter],
      ["mail_item", @letter.merge(id: 2, sent_labels: ["Other"], recipients: [{ member: 2, kept: true, blind: false, read: false, labels: ["Expiring"] }])]])
    import(path, "club")
    bob = claim(mapped_member("club", 2))
    assert_equal ["Empty survives", "Shared"], folder_names(bob)
    assert_equal 4, ImportedMailFolder.visible_to(bob).count
    ImportedMessage.order(:id).first.destroy!
    ImportedMailFolder.prune_empty!
    assert_not ImportedMailFolder.exists?(id: mailbox_folder(bob, "Shared").id, declared: false)
    assert_empty mailbox_folder(bob, "Shared").filings
    assert_not ImportedMailFolder.where(member: bob).any? { |folder| folder.name == "Inferred" }
    assert_equal 3, ImportedMailFolder.visible_to(bob).count
    travel 181.days do
      assert_equal ["Empty survives", "Shared"], ImportedMailFolder.visible_to(bob).map(&:name).sort
      assert_equal ["Empty survives", "Shared"], personal_folders(bob).pluck("name").sort
      assert_equal 1, ImportedMessage.purge_expired!(Time.current)
      assert_empty ImportedMessage.all
      assert_equal ["Empty survives", "Shared"], ImportedMailFolder.visible_to(bob).map(&:name).sort
      assert_empty ImportedMailFiling.all
      after = directory("expired")
      counts = BoardMove::Export.run(after)
      assert_equal 0, counts["mail_item"]
      assert_equal 2, counts["mail_folder"]
      assert_equal ["Empty survives", "Shared"], mail_records(after).pluck("name").sort
      AccountClosure.reapply!(bob, confirmation: bob.name)
      assert_empty ImportedMailFolder.where(member: bob)
    end
  end

  test "invalid declarations, repeated names and guest or unknown mailbox owners fail atomically" do
    invalid = [folder(99, "Unknown"), folder(4, "Guest"), folder(0, "Zero"), folder("2", "String"),
      folder(2, ""), folder(2, "  Spaces  "), folder(2, "\u00a0"), folder(2, "A\nB"), folder(2, "x" * 101),
      folder(2, { name: "Nested" }), ["mail_folder", { member: 2, name: "Wrong key", extra: "yes" }]]
    invalid.each_with_index do |record, index|
      path = package("invalid#{index}", [["mail_item", @letter], record])
      assert_no_difference %w[Member.count MoveReceipt.count ImportReference.count ImportedMessage.count ImportedMailFolder.count ImportedMailFiling.count] do
        assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "invalid").run }
      end
    end
    duplicate = package("duplicate", [folder(2, "Shared"), ["mail_item", @letter], folder(2, "Shared")])
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(duplicate, source: "invalid").run }
    assert_empty ImportedMailFolder.all
    assert_empty ImportedMailFiling.all
  end

  private

  def folder(owner, name) = ["mail_folder", { member: owner, name: name }]
  def directory(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }
  def mapped_member(source, id) = Member.find(ImportReference.find_by!(source: source, kind: "author", original_id: id).local_id)
  def mailbox_folder(member, name) = ImportedMailFolder.where(member: member).find { |item| item.name == name }
  def folder_names(member) = ImportedMailFolder.where(member: member, declared: true).map(&:name).sort

  def claim(member)
    identity = ArchiveIdentity.find_by!(member: member)
    ArchiveIdentity.claim!(identity.issue!(@owner, PASSWORD), PASSWORD, PASSWORD)
  end

  def enter(member)
    post session_path, params: { email: member.name, password: PASSWORD }
    assert_response :redirect
  end

  def personal_folders(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(file.read) do |zip|
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "mail_folder" }
    end
  ensure
    file&.close
  end

  def mail_records(path)
    rows = []
    BoardMove::Package.new(path).each { |row| rows << row if %w[mail_folder mail_item].include?(row["type"]) }
    rows
  end

  def import(path, source, staged: false)
    trial = BoardMove::Import.new(path, source: source)
    assert_no_difference %w[Member.count ImportedMailFolder.count ImportedMessage.count] do
      trial.run
    end
    if staged
      BoardMove::StagedImport.new(path, source: source).resume!(apply: trial.approval, batch_size: 1)
    else
      BoardMove::Import.new(path, source: source).run(apply: trial.approval)
    end
  end

  def package(name, details)
    path = directory(name)
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "phpbb33")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Sample topic", pinned: false, locked: false)
        records.add("post", id: 3, author: 1, name: "Alice", time: @stamp, body: "Published post")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob Clara Guest].each_with_index do |name, index|
        out.add("member", id: index + 1, name: name, time: @stamp, status: index == 3 ? "guest" : "active", signature: "")
      end
      details.each { |kind, row| out.add(kind, **row) }
    end
    path
  end
end
