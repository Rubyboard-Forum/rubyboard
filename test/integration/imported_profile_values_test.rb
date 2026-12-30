require "test_helper"

class ImportedProfileValuesTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @private_field = { "engine" => "smf21", "member" => 17, "field" => "cust_club", "label" => "Club status",
      "personal" => false, "value" => "Restricted file 12", "fingerprint" => "a" * 64 }
    @personal_field = @private_field.merge("field" => "cust_camera", "label" => "My camera",
      "value" => "Cámara #44", "personal" => true, "fingerprint" => "b" * 64)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "an identical live field can be restored across versions but a private copy keeps its provenance" do
    freeze_time do
      original = write_package("old", [@personal_field])
      updated = @personal_field.merge("engine" => "smf20")
      current = write_package("new", [updated], engine: "smf20")
      match = BoardMove::ContentComparison.compare(original, current)
      assert match[:exact_content]
      assert_equal({ "smf21_to_smf20" => 1 }, match[:profile_version_changes])
      assert_equal 1, match.dig(:comparisons, "profile_value", :matched)
      refute_includes match.to_json, "Cámara"

      [updated.merge("value" => "Changed"), updated.merge("label" => "New"),
        updated.merge("fingerprint" => "c" * 64), updated.merge("engine" => "mybb18")].each_with_index do |record, i|
        changed = write_package("different-#{i}", [record], engine: record.fetch("engine"))
        comparison = BoardMove::ContentComparison.compare(original, changed)
        refute comparison[:exact_content]
        assert_empty comparison[:profile_version_changes]
        assert_equal 1, comparison.dig(:comparisons, "profile_value", :missing)
      end

      held = write_package("held", [], archived: [updated.merge("personal" => false)])
      other = write_package("other", [], archived: [@personal_field.merge("personal" => false)])
      [original, other].each do |source|
        comparison = BoardMove::ContentComparison.compare(source, held)
        assert_empty comparison[:profile_version_changes]
        assert_equal 1, comparison.dig(:comparisons, "profile_value", :missing)
      end
      private_field = write_package("hidden", [updated.merge("personal" => false)], engine: "smf20")
      privacy = BoardMove::ContentComparison.compare(original, private_field)
      refute privacy[:exact_content]
      assert_equal 1, privacy.dig(:comparisons, "profile_personal", :missing)
    end
  end

  test "rehearsal, separate identities, protected download, repeat migration and closure" do
    owner = create_member(name: "Host", role: "owner")
    other = create_member(name: "Sam")
    source = write_package("old", [@private_field, @personal_field])
    trial = BoardMove::Import.new(source, source: "club")
    trial.run
    assert_empty ImportedProfileValue.all
    BoardMove::Import.new(source, source: "club").run(apply: trial.approval)
    assert_equal 2, MoveReceipt.sole.packaged.fetch("profile")
    member = ArchiveIdentity.pending.sole.member
    refute_equal "Sam", member.name
    assert_equal [member.id], ImportedProfileValue.distinct.pluck(:member_id)
    [other, owner].each { |reader| assert_empty personal_values(reader) }
    record = ImportedProfileValue.find_by!(field: "cust_club")
    assert_equal "Restricted file 12", record.value
    refute_includes record.label_before_type_cast, "Club status"
    refute_includes record.value_before_type_cast, "Restricted file 12"

    code = ArchiveIdentity.pending.sole.issue!(owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "my long new secret", "my long new secret")
    get member_path(member)
    assert_response :ok
    [@private_field, @personal_field].each do |row|
      assert_not_includes response.body, row["label"]
      assert_not_includes response.body, row["value"]
    end
    assert_equal [@personal_field.slice("field", "label", "value", "engine")],
      personal_values(member).map { |row| row.except("type") }

    next_dir = directory("repeat")
    assert_equal 2, BoardMove::Export.run(next_dir).fetch("profile")
    fields = []
    BoardMove::Package.new(next_dir).each { |r| fields << r.except("type") if r["type"] == "profile" }
    assert_equal [@private_field, @personal_field].map { |row| row.merge("member" => member.id) }.sort_by { |row| row["field"] },
      fields.sort_by { |row| row["field"] }
    repeat = BoardMove::Import.new(next_dir, source: "again")
    repeat.run
    BoardMove::StagedImport.new(next_dir, source: "again").resume!(apply: repeat.approval, batch_size: 1)
    assert_equal 4, ImportedProfileValue.count
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_empty ImportedProfileValue.where(member: member)
    assert_equal 2, ImportedProfileValue.count
    assert_raises(PersonalArchive::SignedOut) { PersonalArchive.new(member).build }
  end

  test "an unmatched foreign field stays encrypted and private across claim, personal download and re-export" do
    owner = create_member(name: "Host", role: "owner")
    former = @personal_field.merge("engine" => "phpbb33", "label" => "Old reference", "value" => "Former club 2789")
    path = write_package("archived", [@personal_field], archived: [former])
    trial = BoardMove::Import.new(path, source: "society")
    trial.run
    assert_empty ImportedProfileValue.all
    BoardMove::StagedImport.new(path, source: "society").resume!(apply: trial.approval, batch_size: 1)
    sign_in(owner)
    get admin_import_audit_path("society")
    assert_response :ok
    assert_select "summary", "Private member data"
    assert_select ".move-receipt p", /1 unmatched profile value/
    assert_not_includes response.body, former["value"]
    assert_not_includes response.body, former["label"]
    assert_equal 1, MoveReceipt.sole.retained("profile_archive")
    assert_equal 1, MoveReceipt.sole.retained("profile")
    record = ImportedProfileValue.where(archived: true).sole
    assert_equal former["value"], record.value
    refute record.personal?
    refute_includes record.label_before_type_cast, former["label"]
    refute_includes record.value_before_type_cast, former["value"]
    code = ArchiveIdentity.pending.sole.issue!(owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "my long new secret", "my long new secret")
    get member_path(member)
    assert_response :ok
    assert_not_includes response.body, former["value"]
    assert_equal [@personal_field["value"]], personal_values(member).map { |field| field.fetch("value") }
    returned = directory("repeat")
    assert_equal 1, BoardMove::Export.run(returned).fetch("profile_archive")
    archived = []
    BoardMove::Package.new(returned).each { |row| archived << row if row["type"] == "profile_archive" }
    assert_equal [former.merge("member" => member.id, "personal" => false, "type" => "profile_archive")], archived
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_empty ImportedProfileValue.where(member: member)
  end

  test "reject bad fields, duplicates, guest associations and unknown members before committing" do
    bad = [{ "member" => 18 }, { "member" => 22 }, { "personal" => "1" }, { "engine" => "phpbb33" },
      { "label" => "" }, { "field" => "abc;error" }, { "value" => "é" * 131_073 },
      { "fingerprint" => "a" * 63 }, {}]
    bad.each_with_index do |attrs, i|
      path = write_package("bad#{i}", [@private_field, @private_field.merge(attrs)])
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "old").run }
      assert_empty ImportedProfileValue.all
      assert_empty Member.all
    end
  end

  test "stock profile text stays archived after claim, re-export, comparison and account closure" do
    freeze_time
    owner = create_member(name: "Host", role: "owner")
    column, label = "website_url", "Website"
    website = { "engine" => "smf21", "member" => 17, "field" => "builtin:#{column}", "label" => label,
      "personal" => false, "value" => "https://example.invalid/café?literal=&amp;<text>",
      "fingerprint" => BoardMove::BuiltinProfile.fingerprint("smf21", column, label) }
    path = write_package("builtin", [@personal_field], archived: [website])
    trial = BoardMove::Import.new(path, source: "society")
    trial.run
    assert_empty ImportedProfileValue.all
    BoardMove::Import.new(path, source: "society").run(apply: trial.approval)
    assert_equal 1, MoveReceipt.sole.retained("profile_archive")
    record = ImportedProfileValue.where(archived: true).sole
    assert_equal website["value"], record.value
    refute record.personal?
    refute_includes record.label_before_type_cast, website["label"]
    refute_includes record.value_before_type_cast, website["value"]

    code = ArchiveIdentity.pending.sole.issue!(owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "my long new secret", "my long new secret")
    get member_path(member)
    assert_response :ok
    refute_includes response.body, website["value"]
    assert_equal [@personal_field["value"]], personal_values(member).map { |field| field.fetch("value") }
    returned = directory("builtin-return")
    BoardMove::Export.run(returned)
    exported = []
    BoardMove::Package.new(returned).each { |row| exported << row if row["type"] == "profile_archive" }
    assert_equal [website.merge("type" => "profile_archive", "member" => member.id)], exported
    comparison = BoardMove::ContentComparison.compare(path, returned).fetch(:comparisons)
    assert_equal({ matched: 2, missing: 0, added: 0 }, comparison.fetch("profile_value"))
    assert_equal({ matched: 1, missing: 0, added: 0 }, comparison.fetch("profile_personal"))

    edited = write_package("builtin-edit", [@personal_field], archived: [website.merge("value" => "Later website")])
    comparison = BoardMove::ContentComparison.compare(path, edited).fetch(:comparisons)
    assert_equal({ matched: 1, missing: 1, added: 1 }, comparison.fetch("profile_value"))
    held = write_package("builtin-held", [], archived: [website, @personal_field.merge("personal" => false)])
    comparison = BoardMove::ContentComparison.compare(path, held).fetch(:comparisons)
    assert_equal({ matched: 2, missing: 0, added: 0 }, comparison.fetch("profile_value"))
    assert_equal({ matched: 0, missing: 1, added: 0 }, comparison.fetch("profile_personal"))

    %w[profile profile_archive].each do |kind|
      forged = website.merge("type" => kind, "personal" => true)
      assert_raises(BoardMove::Invalid) { BoardMove::ProfileRecord.validate!(forged) }
    end
    assert_raises(BoardMove::Invalid) { BoardMove::ProfileRecord.validate!(website.merge("type" => "profile")) }
    assert_raises(BoardMove::Invalid) { BoardMove::ProfileRecord.validate!(website.merge("label" => "Email")) }
    assert_raises(BoardMove::Invalid) { BoardMove::ProfileRecord.validate!(website.merge("field" => "builtin:email_address")) }
    assert_raises(BoardMove::Invalid) { BoardMove::ProfileRecord.validate!(website.merge("engine" => "phpbb33")) }
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_empty ImportedProfileValue.where(member: member)
  end

  test "native restoration requires explicit consent on a matching engine and account" do
    messages = []
    issue = ->(*args) { messages << args }
    accounts = Struct.new(:ids) { def guest?(_) = false }.new({ 17 => 18 })
    held = BoardMove::ProfileRecord::Writer.new(nil, "smf21", issue: issue, restore: "no")
    held.apply(@private_field, accounts)
    other = BoardMove::ProfileRecord::Writer.new(nil, "mybb18", issue: issue, restore: "yes")
    other.apply(@private_field, accounts)
    refute_equal held.approval_input, other.approval_input
    assert_equal 2, messages.length
    assert_includes messages.first.last, "disabled"
    assert_includes messages.last.last, "another forum engine"
    assert_not_includes messages.to_s, "Restricted file"
    assert_raises(BoardMove::Invalid) { held.apply(@private_field.merge("member" => 100), accounts) }
    assert_raises(BoardMove::Invalid) { BoardMove::ProfileRecord::Writer.new(nil, "smf21", issue: issue, restore: "all") }
  end

  private

  def personal_values(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(file.read) do |zip|
      data = zip.read("data.jsonl")
      refute_includes data, @private_field["value"]
      return data.lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "imported_profile" }
    end
  ensure
    file&.close
  end

  def directory(name)
    @root.join(name).tap { |dir| dir.mkdir(0o700) }
  end

  def write_package(name, fields, archived: [], engine: "smf21")
    path = directory(name)
    package = BoardMove::Package.new(path)
    package.write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, engine)
        discussion.add("forum", id: 1, name: "Old cameras")
        discussion.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Sam", time: 4.years.ago.to_i, signature: "", status: "active")
      out.add("member", id: 18, name: "Guest", time: 4.years.ago.to_i, signature: "", status: "guest")
      fields.each { |field| out.add("profile", **field) }
      archived.each { |field| out.add("profile_archive", **field) }
    end
    path
  end
end
