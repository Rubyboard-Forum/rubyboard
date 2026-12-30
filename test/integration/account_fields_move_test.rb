require "test_helper"

class AccountFieldsMoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("account-field-")).realpath
    @time = 3.days.ago.to_i
    @fields = { "engine" => "phpbb33", "values" => { "user_options" => 2**30 + 8, "user_new" => 0,
      "user_birthday" => " 4- 9-1988", "user_jabber" => "private@example.test" },
      "context" => { "new_member_post_limit" => 3 } }
  end

  teardown do
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a move keeps the original bits and exports later reader choices separately" do
    package = source(@fields)
    member = import(package)
    assert_equal [false, true, true, false], member.attributes.values_at(*BoardMove::AccountFields::DEFAULTS.keys)
    assert_equal @fields, ArchiveIdentity.sole.account_fields
    exported, row = export
    assert_equal @fields, row["account_fields"]
    result = BoardMove::ContentComparison.compare(package, exported)
    assert_equal({ matched: 1, missing: 0, added: 0 }, result.dig(:comparisons, "account_fields"))
    member.update!(show_images: true, show_videos: false)
    updated, row = export
    assert_equal @fields.merge("reading" => { "show_images" => true, "show_videos" => false }), row["account_fields"]
    delta = BoardMove::ContentComparison.compare(exported, updated)
    refute delta[:exact_content]
    assert_equal({ matched: 0, missing: 1, added: 1 }, delta.dig(:comparisons, "account_fields"))
    refute_includes delta.to_json, "private@example.test"
    refute_includes delta.to_json, "1988"
    member.update!(show_images: false, show_videos: true)
    assert_equal @fields, export.last["account_fields"]
  end

  test "comparison ignores key order but detects even a single policy edit" do
    initial = source(@fields)
    reordered = source(@fields.merge("values" => @fields["values"].to_a.reverse.to_h))
    assert BoardMove::ContentComparison.compare(initial, reordered).fetch(:exact_content)
    altered = source(@fields.merge("context" => { "new_member_post_limit" => 0 }))
    refute BoardMove::ContentComparison.compare(initial, altered).fetch(:exact_content)
  end

  test "claimed originals never enter a personal archive and closure removes them" do
    member = import(source(@fields))
    identity = ArchiveIdentity.sole
    owner = create_member(name: "Host", role: "owner")
    code = identity.issue!(owner, "correct horse battery staple")
    member = ArchiveIdentity.claim!(code, "new private password", "new private password")
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(StringIO.new(file.read)) do |zip|
      record = JSON.parse(zip.read("profile.json"))
      assert_equal false, record.fetch("show_images")
      refute record.key?("account_fields")
      zip.each do |entry|
        refute_includes zip.read(entry.name), "private@example.test"
      end
    end
    assert_equal @fields, export.last["account_fields"]
    AccountClosure.reapply!(member, confirmation: member.name)
    refute ArchiveIdentity.exists?(identity.id)
    refute export.last.key?("account_fields")
  ensure
    file&.close
  end

  private

  def import(path)
    rehearsal = BoardMove::Import.new(path, source: "workshop")
    assert_no_difference %w[ArchiveIdentity.count Member.count] do
      rehearsal.run
    end
    BoardMove::Import.new(path, source: "workshop").run(apply: rehearsal.approval)
    Member.sole
  end

  def directory
    @root.join(SecureRandom.hex(5)).tap { |dir| dir.mkdir(0o700) }
  end

  def export
    path = directory
    BoardMove::Export.run(path)
    row = nil
    BoardMove::Package.new(path).each { |item| row = item if item["type"] == "member" && item["name"] != "Host" }
    [path, row]
  end

  def source(fields)
    path = directory
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "phpbb33")
        writer.add("forum", id: 1, name: "Gallery")
        writer.add("topic", id: 1, title: "Lakeside walk", pinned: false, locked: false)
        writer.add("post", id: 1, author: 1, name: "Marta", time: @time, body: "A walk")
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Marta", time: @time, signature: "", status: "active", account_fields: fields)
    end
    path
  end
end
