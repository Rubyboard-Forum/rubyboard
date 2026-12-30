require "test_helper"

class ArchivedSignaturesTest < ActionDispatch::IntegrationTest
  SIGNATURE = "[url=https://example.invalid/path]Cámara[/url]".freeze
  PASSWORD = "correct horse battery staple".freeze

  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @owner = create_member(name: "Host", role: "owner")
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "hidden signature survives a private move and claim but has no public path" do
    identity = import("", SIGNATURE)
    member = identity.member
    assert identity.signature_hidden?
    assert_equal SIGNATURE, identity.signature
    assert_empty member.signature
    refute_includes identity.ciphertext_for(:signature), SIGNATURE
    assert_equal ["", SIGNATURE], exported(member).values_at("signature", "archived_signature")
    assert_equal SIGNATURE, profile(member)["archived_signature"]
    claim(identity)
    member.reload
    assert_empty member.signature
    get member_path(member)
    assert_response :ok
    refute_includes response.body, "Cámara"
    sign_in(@owner)
    get edit_profile_path
    assert_select "input[name=discard_archived_signature]", count: 0
    patch profile_path, params: { member: { name: @owner.name }, member_id: member.id, discard_archived_signature: "1" }
    assert_equal SIGNATURE, identity.reload.signature
    refute profile(@owner).key?("archived_signature")
    reset!
    post session_path, params: { email: member.name, password: PASSWORD }
    get edit_profile_path(discard_archived_signature: "1")
    assert_response :ok
    assert_select "input[name=discard_archived_signature]:not([checked])"
    refute_includes response.body, "Cámara"
    post personal_export_path, params: { current_password: PASSWORD }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      assert_equal SIGNATURE, JSON.parse(zip.read("profile.json"))["archived_signature"]
      assert_includes zip.read("Start here.txt"), "archived_signature"
      refute_includes zip.read("data.jsonl"), "example.invalid/path"
    end
    patch profile_path, params: { member: { signature: "x" * 161 }, discard_archived_signature: "1" }
    assert_response :unprocessable_content
    assert_equal SIGNATURE, identity.reload.signature
    patch profile_path, params: { member: { signature: "", locale: "es-ES" } }
    get edit_profile_path
    assert_includes response.body, "Tu firma original es privada."
    patch profile_path, params: { member: { signature: "" }, discard_archived_signature: "1" }
    assert_response :redirect
    assert_nil identity.reload.signature
    refute profile(member).key?("archived_signature")
    refute exported(member).key?("archived_signature")
  end

  test "a long existing native signature preserves only a public preview and a private tail until an edit" do
    preview = "á" * 160
    whole = preview + " Private ending"
    identity = import(whole)
    member = claim(identity)
    assert_equal preview, member.signature
    assert_equal [preview, whole], exported(member).values_at("signature", "archived_signature")
    assert_equal whole, profile(member)["archived_signature"]
    post session_path, params: { email: member.name, password: PASSWORD }
    patch profile_path, params: { member: { signature: "My own words" } }
    assert_response :redirect
    assert_nil identity.reload.signature
    assert_equal ["My own words", nil], exported(member).values_at("signature", "archived_signature")
    refute profile(member.reload).key?("archived_signature")
  end

  test "a cleared public preview is not a hidden signature, and closure removes private originals" do
    identity = import("a" * 161)
    identity.member.update!(signature: "")
    refute exported(identity.member).key?("archived_signature")
    refute profile(identity.member).key?("archived_signature")
    identity.update!(signature_hidden: true)
    member = claim(identity)
    assert_equal "a" * 161, profile(member)["archived_signature"]
    AccountClosure.reapply!(member, confirmation: member.name)
    refute ArchiveIdentity.exists?(member: member)
    assert_raises(PersonalArchive::SignedOut) { PersonalArchive.new(member).build }
    refute exported(member).key?("archived_signature")
  end

  test "saving an unchanged multiline preview preserves the original and allows a separate discard" do
    preview = "a\n" + "b" * 158
    member = create_member(signature: preview)
    identity = ArchiveIdentity.create!(member: member, claimed_at: Time.current, status: "active", signature: preview + " tail")
    sign_in(member)
    browser_text = preview.gsub("\n", "\r\n")
    patch profile_path, params: { member: { locale: "es-ES", signature: browser_text } }
    assert_response :see_other
    assert_equal "es-ES", member.reload.locale
    assert_equal preview, member.signature
    assert_equal preview + " tail", identity.reload.archived_signature_for(member)
    patch profile_path, params: { member: { signature: browser_text }, discard_archived_signature: "1" }
    assert_response :see_other
    assert_nil identity.reload.signature
    assert_equal preview, member.reload.signature
  end

  test "old CRLF bytes survive a change of theme but an actual edit removes the private tail" do
    preview = "a\r\n" + "b" * 157
    member = create_member(signature: preview)
    identity = ArchiveIdentity.create!(member: member, claimed_at: Time.current, status: "active", signature: preview + " tail")
    sign_in(member)
    patch profile_path, params: { member: { theme: "classic", signature: preview.delete("\r") } }
    assert_response :see_other
    assert_equal preview, member.reload.signature
    assert_equal preview + " tail", identity.reload.archived_signature_for(member)
    patch profile_path, params: { member: { signature: "c\r\n" + "d" * 158 } }
    assert_response :see_other
    assert_nil identity.reload.signature
    assert_equal "c\n" + "d" * 158, member.reload.signature
  end

  test "the private field must not carry unrelated, invalid or guest data" do
    [ ["Published", SIGNATURE, "active"], ["", SIGNATURE, "guest"], ["", "", "active"],
      ["", "x\0y", "active"], ["", "X" * 65_536, "active"], ["", 1, "restricted"] ].each do |visible, original, status|
      error = assert_raises(BoardMove::Invalid) { fixture(visible, original, status).each { |_| } }
      refute_includes error.message, "Cámara"
    end
    public_text = fixture(SIGNATURE)
    hidden = fixture("", SIGNATURE)
    lost = fixture("")
    assert_equal({ matched: 1, missing: 0, added: 0 },
      BoardMove::ContentComparison.compare(public_text.directory, hidden.directory)[:comparisons]["signature"])
    expanded = BoardMove::ContentComparison.compare(hidden.directory, public_text.directory)
    refute expanded[:exact_content]
    assert_equal({ matched: 0, missing: 1, added: 1 }, expanded[:comparisons]["signature_display"])
    assert_equal 1, BoardMove::ContentComparison.compare(hidden.directory, lost.directory)[:comparisons]["signature"][:missing]
  end

  private

  def directory = @root.join(SecureRandom.hex(5)).tap { |path| path.mkdir(0o700) }

  def fixture(visible, original = nil, status = "active")
    package = BoardMove::Package.new(directory)
    package.write("mybb18") do |records|
      BoardTransfer.new_file(package.discussions) do |out|
        discussion = BoardTransfer::Writer.new(out, "mybb18")
        discussion.add("forum", id: 1, name: "Old discussions")
        discussion.add("topic", id: 1, title: "History", pinned: false, locked: false)
        discussion.add("post", id: 1, author: 5, name: "Marta", time: 1000, body: "Member post")
        discussion.finish
      end
      records.add("section", id: 1, name: "Club", position: 1)
      records.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "review")
      records.add("member", id: 5, name: "Marta", time: 1000, signature: visible, status: status,
        **(original.nil? ? {} : { archived_signature: original }))
    end
    package
  end

  def import(visible, original = nil)
    path = fixture(visible, original).directory
    trial = BoardMove::Import.new(path, source: "river")
    trial.run
    BoardMove::Import.new(path, source: "river").run(apply: trial.approval)
    ArchiveIdentity.sole
  end

  def exported(member)
    path = directory
    BoardMove::Export.run(path)
    row = nil
    BoardMove::Package.new(path).each { |item| row = item if item["type"] == "member" && item["id"] == member.id }
    row || flunk("Missing member")
  end

  def claim(identity)
    code = identity.issue!(@owner, PASSWORD)
    ArchiveIdentity.claim!(code, PASSWORD, PASSWORD)
  end

  def profile(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(StringIO.new(file.read)) { |zip| return JSON.parse(zip.read("profile.json")) }
  ensure
    file&.close
  end
end
