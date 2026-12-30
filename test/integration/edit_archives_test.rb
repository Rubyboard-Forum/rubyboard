require "test_helper"

class EditArchivesTest < ActionDispatch::IntegrationTest
  setup do
    @scratch = Pathname.new(Dir.mktmpdir("edit-archives-")).realpath
    @author = create_member(name: "Writer")
    @peer = create_member(name: "Reader")
    @owner = create_member(name: "Host", role: "owner")
    @archived = Member.create!(name: "archive_internal", suspended_at: Time.current)
    ImportReference.create!(source: "source", kind: "author", original_id: 8, local_id: @archived.id, original_name: "Historical editor")
    ArchiveIdentity.create!(member: @archived, status: "active", contact: "archive-email@example.invalid")
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Open discussion", access_mode: "public")
    @private_forum = category.forums.create!(name: "Private discussion", access_mode: "members")
    @post = @forum.start_topic(@author, "Open topic", "Old author body").posts.sole
    @post.update_column(:created_at, 5.minutes.ago)
    @imported = import_edit(@post, "Source correction", editor: @archived, count: 3)
    @unknown = import_edit(@post, "Unidentified source edit", count: 1)
    @legacy = @post.revisions.create!(body: "Legacy previous body", markup: "plain", created_at: 4.minutes.ago)
    @post.update_column(:revision_number, 1)
    @post.revise!(@author, "Body before staff correction", revision: 1)
    @post.staff_revise!(@owner, "Current published body", reason: "Internal staff note", markup: "plain",
      revision: PostRemoval.revision(@post.reload))
    @local_revisions = @post.revisions.order(:id).to_a

    @private_post = @private_forum.start_topic(@author, "Private topic", "Current private post").posts.sole
    @private_edit = import_edit(@private_post, "Private source reason", editor: @archived)
    @private_revision = @private_post.revisions.create!(body: "Private previous body", markup: "plain", editor: @author)
    @peer_post = @forum.start_topic(@peer, "Peer topic", "Current peer post").posts.sole
    @peer_edit = import_edit(@peer_post, "Peer source reason", editor: @peer)
    @peer_revision = @peer_post.revisions.create!(body: "Peer previous body", markup: "plain", editor: @peer)
    @removed = @forum.start_topic(@author, "Removed topic", "Removed body").posts.sole
    @removed_edit = import_edit(@removed, "Removed source reason", editor: @author)
    @removed_revision = @removed.revisions.create!(body: "Removed previous body", markup: "plain", editor: @author)
    PostRemoval.change!(@removed, actor: @owner, revision: PostRemoval.revision(@removed.reload), restore: false,
      reason: "Internal removal note")
  end

  teardown { FileUtils.remove_entry_secure(@scratch.to_s) }

  test "a link cannot request earlier versions on a member's behalf" do
    sign_in(@author)
    get personal_export_path(previous_text: "1")
    assert_select "input[type=checkbox][name=previous_text]:not([checked])"
    post personal_export_path(previous_text: "1"), params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      assert_no_previous_or_private_notes(zip.read("data.jsonl"))
      assert_no_previous_or_private_notes(zip.read("My writing.txt"))
    end
  end

  test "only an explicit password-confirmed request includes earlier readable versions" do
    sign_in(@author)
    get personal_export_path
    assert_select "input[type=checkbox][name=previous_text]:not([checked])"
    post personal_export_path, params: { previous_text: "1", current_password: "wrong" }
    assert_response :unprocessable_content
    assert_select "input[type=checkbox][name=previous_text][checked]"
    archive = download(previous_text: "1")
    versions = json_rows(archive).fetch("previous_text")
    assert_equal [@post.id, @private_post.id], versions.pluck("post_id").uniq.sort
    assert_includes archive.fetch("My writing.txt"), "Old author body"
    assert_includes versions.pluck("body"), "Private previous body"
    refute_match(/Peer previous body|Removed previous body|Internal staff note|Internal removal note/, archive.values.join)
    @private_forum.update!(access_mode: "staff")
    archive = download(previous_text: "1")
    refute_includes archive.values.join, "Private previous body"
    assert_equal [@post.id], json_rows(archive).fetch("previous_text").pluck("post_id").uniq
    assert_no_previous_or_private_notes(download.values.join)
  end

  test "personal ZIP gives the author edit metadata for readable live posts only" do
    sign_in(@author)
    get personal_export_path
    assert_response :success
    assert_includes response.body, "edit records"
    data = download
    rows = json_rows(data)
    posts = rows.fetch("post").index_by { |row| row.fetch("id") }
    assert_equal [@post.id, @private_post.id], posts.keys.sort
    assert_equal @post.reload.last_edited_at.utc.iso8601(6), posts.fetch(@post.id)["last_edited_at"]
    revisions = rows.fetch("post_revision").index_by { |row| row.fetch("id") }
    assert_equal (@local_revisions.map(&:id) + [@private_revision.id]).sort, revisions.keys.sort
    assert_revision_rows(revisions)
    historical = rows.fetch("historical_edit").index_by { |row| row.fetch("id") }
    assert_equal [@imported.id, @unknown.id, @private_edit.id].sort, historical.keys.sort
    assert_historical_rows(historical)
    assert_no_previous_or_private_notes(data.values.join)
    refute_match(/Peer source reason|Current peer post/, data.values.join)

    @private_forum.update!(access_mode: "staff")
    data = download
    rows = json_rows(data)
    assert_equal [@post.id], rows.fetch("post").pluck("id")
    assert_equal @local_revisions.map(&:id), rows.fetch("post_revision").pluck("id")
    assert_equal [@imported.id, @unknown.id], rows.fetch("historical_edit").pluck("id")
    refute_match(/Private source reason|Current private post|Private topic/, data.values.join)

    delete session_path
    sign_in(@owner)
    rows = json_rows(download)
    # Even though the owner can moderate these forums and authored the staff
    # correction, the author's edit history stays with the post author.
    refute rows.key?("post_revision")
    refute rows.key?("historical_edit")
  end

  test "portable owner export retains live metadata in private and public forums but reader archive has no history" do
    @private_forum.update!(access_mode: "staff")
    destination = @scratch.join("owner")
    counts = BoardExports::Portable.new(destination).run
    posts = records(destination, "posts").index_by { |row| row.fetch("id") }
    assert_equal [@post.id, @private_post.id, @peer_post.id], posts.keys.sort
    assert_equal @post.reload.last_edited_at.utc.iso8601(6), posts.fetch(@post.id)["last_edited_at"]
    revisions = records(destination, "post_revisions").index_by { |row| row.fetch("id") }
    assert_equal (@local_revisions.map(&:id) + [@private_revision.id, @peer_revision.id]).sort, revisions.keys.sort
    assert_revision_rows(revisions)
    historical = records(destination, "historical_post_edits").index_by { |row| row.fetch("id") }
    assert_equal [@imported.id, @unknown.id, @private_edit.id, @peer_edit.id].sort, historical.keys.sort
    assert_historical_rows(historical)
    assert_equal "Private source reason", historical.fetch(@private_edit.id)["reason"]
    assert_equal "Peer source reason", historical.fetch(@peer_edit.id)["reason"]
    refute_includes records(destination, "members").pluck("id"), @archived.id

    manifest = JSON.parse(destination.join("manifest.json").read)
    { "post_revisions.jsonl" => revisions.size, "historical_post_edits.jsonl" => historical.size }.each do |name, count|
      assert_equal count, counts.fetch(name)
      assert_equal count, manifest.fetch("tables").fetch(name)
      assert_equal Digest::SHA256.file(destination.join(name)).hexdigest, manifest.fetch("sha256").fetch(name)
      assert_equal 0o600, destination.join(name).stat.mode & 0o777
    end
    assert_no_previous_or_private_notes(destination.children.map(&:read).join)

    public_archive = @scratch.join("reader")
    BoardExports::Archive.new(public_archive).run
    refute public_archive.join("post_revisions.jsonl").exist?
    refute public_archive.join("historical_post_edits.jsonl").exist?
    public_text = public_archive.children.map(&:read).join
    assert_includes public_text, "Current published body"
    assert_no_previous_or_private_notes(public_text)
    refute_match(/Source correction|Unidentified source edit|Historical editor|Private source reason|Peer source reason/, public_text)
  end

  private

  def import_edit(post, reason, editor: nil, count: 1)
    time = Time.current
    post.update_column(:last_edited_at, time)
    post.historical_edits.create!(edited_at: time, edit_count: count, editor: editor, reason: reason)
  end

  def download(previous_text: nil)
    post personal_export_path, params: { previous_text: previous_text, current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read] }
    end
  end

  def json_rows(data)
    data.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }.group_by { |row| row.fetch("type") }
  end

  def records(destination, name)
    destination.join("#{name}.jsonl").readlines.map { |line| JSON.parse(line) }
  end

  def assert_revision_rows(revisions)
    legacy, own, staff = @local_revisions.map { |revision| revisions.fetch(revision.id) }
    assert_equal [nil, nil], legacy.values_at("editor_id", "editor_name")
    assert_equal [@author.id, @author.name], own.values_at("editor_id", "editor_name")
    assert_equal [@owner.id, @owner.name], staff.values_at("editor_id", "editor_name")
    assert_equal @local_revisions.last.created_at.utc.iso8601(6), staff.fetch("created_at")
    revisions.each_value do |row|
      refute row.key?("body")
      refute row.key?("reason")
    end
  end

  def assert_historical_rows(historical)
    known = historical.fetch(@imported.id)
    assert_equal [@post.id, @archived.id, "Historical editor", 3, "Source correction"],
      known.values_at("post_id", "editor_id", "editor_name", "edit_count", "reason")
    assert_equal @imported.edited_at.utc.iso8601(6), known.fetch("edited_at")
    assert_equal [nil, nil, "Unidentified source edit"], historical.fetch(@unknown.id).values_at("editor_id", "editor_name", "reason")
  end

  def assert_no_previous_or_private_notes(text)
    refute_match(/Old author body|Legacy previous body|Body before staff correction|Private previous body|Peer previous body|Removed body|Removed previous body|Removed source reason|Internal staff note|Internal removal note|archive-email@example.invalid|archive_internal/, text)
  end
end
