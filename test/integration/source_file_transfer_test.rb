require "test_helper"

class SourceFileTransferTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"
  IMAGE = { "filename" => "../private-negative-ñ.png", "comment" => "<em>Private caption</em>\r\n&", "uploaded" => 0 }.freeze
  FILE = { "filename" => "private-notes-β.txt", "comment" => "", "uploaded" => 4_294_967_295 }.freeze

  setup do
    @previous = ENV.delete("PRESERVE_POST_FILES")
    @root = Pathname.new(Dir.mktmpdir).realpath
    @png = file_fixture("landscape.png").binread
  end

  teardown do
    ENV["PRESERVE_POST_FILES"] = @previous
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "metadata is encrypted and private moves preserve it exactly without altering the public file" do
    path = package do |out|
      out.image("image", @png, id: 8, post: 11, alt: "Lake", downloads: 3, source_file: IMAGE)
      out.image("attachment", "Itinerary", id: 9, post: 11, name: "folder/trip.txt", downloads: 7, released: true, source_file: FILE)
    end
    trial = import(path)
    refute_includes trial.issues.to_json, "private-"
    image, file = PostImage.sole, PostAttachment.held.sole
    assert_encrypted image, IMAGE
    assert_encrypted file, FILE
    assert_equal [3, 7], [image.download_count, file.download_count]
    assert_equal ["Lake", "trip.txt"], [image.alt_text, file.name]
    assert_equal "Itinerary", file.verified_bytes
    assert_not_equal 0, image.created_at.to_i
    assert_not_equal FILE["uploaded"], file.created_at.to_i
    returned = exported
    assert_equal IMAGE, returned.fetch("image").sole.fetch("source_file")
    assert_equal FILE, returned.fetch("attachment").sole.fetch("source_file")
    refute returned.fetch("attachment").sole.fetch("released")
  end

  test "a staged native import carries quarantined image evidence with the held file, including large decoded text" do
    details = { "filename" => "ñ" * 4096, "comment" => ("☀" * 21_845) }
    path = package do |out|
      PostImage::PER_POST.times { |id| out.image("image", @png, id: id + 1, post: 11, alt: "Lake") }
      out.image("image", @png, id: 25, post: 11, alt: "Unpublished", source_file: details)
    end
    import(path, staged: true)
    assert_equal "Photo 25.jpg", PostAttachment.held.sole.name
    assert_equal details, PostAttachment.held.sole.source_file
    assert PostImage.all.all? { |image| image.source_file.nil? }
    returned = exported
    assert_equal details, returned.fetch("attachment").sole.fetch("source_file")
    assert returned.fetch("image").none? { |row| row.key?("source_file") }
  end

  test "no default file details are invented for locally created photos or a legacy import" do
    writer = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Trips")
    entry = forum.start_topic(writer, "Lake", "Swans").posts.sole
    local = PostImage.create!(member: writer, post: entry, jpeg: BoardImage.process!(StringIO.new(@png)), alt_text: "Lake")
    assert_nil local.reload.source_file
    import(package { |out| out.image("attachment", "Old", id: 9, post: 11, name: "old.txt", released: false) })
    assert_nil PostAttachment.held.sole.source_file
    returned = exported
    assert_not returned.fetch("image").sole.key?("source_file")
    assert_not returned.fetch("attachment").sole.key?("source_file")
  end

  test "only an explicit local photo export records the upload second without inventing legacy dates" do
    writer = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Trips")
    entry = forum.start_topic(writer, "Lake", "Swans").posts.sole
    local = PostImage.create!(member: writer, post: entry, jpeg: BoardImage.process!(StringIO.new(@png)),
      alt_text: "Lake", created_at: 4.hours.ago.change(usec: 700_000))
    import(package do |out|
      out.image("image", @png, id: 8, post: 11, alt: "Hill")
      out.image("image", @png, id: 9, post: 11, alt: "Vale", source_file: { "filename" => "original.png" })
    end)
    ENV["PRESERVE_POST_FILES"] = "yes"
    rows = exported.fetch("image").index_by { |row| row.fetch("alt") }
    assert_equal({ "uploaded" => local.created_at.to_i }, rows.fetch("Lake").fetch("source_file"))
    assert_not rows.fetch("Hill").key?("source_file")
    assert_equal({ "filename" => "original.png" }, rows.fetch("Vale").fetch("source_file"))
    assert_nil local.reload.source_file
  end

  test "evidence stays out of topic pages, downloads and the claimed author's personal ZIP" do
    owner = create_member(name: "Host", role: "owner")
    import(package do |out|
      out.image("image", @png, id: 8, post: 11, alt: "Lake", source_file: IMAGE)
      out.image("attachment", "Itinerary", id: 9, post: 11, name: "trip.txt", released: false, source_file: FILE)
    end)
    image, file = PostImage.sole, PostAttachment.held.sole
    entry = image.post
    identity = ArchiveIdentity.find_by!(member: image.member)
    author = ArchiveIdentity.claim!(identity.issue!(owner, PASSWORD), PASSWORD, PASSWORD)
    entry.topic.forum.update!(access_mode: "public")
    file.update!(released_at: Time.current)
    get topic_path(entry.topic)
    assert_response :ok
    assert_includes response.body, "trip.txt"
    assert_includes response.body, "Lake"
    assert_private response.body
    get post_attachment_path(entry, file)
    assert_response :ok
    assert_equal "Itinerary", response.body
    assert_private response.headers["Content-Disposition"]
    post session_path, params: { email: author.name, password: PASSWORD }
    assert_response :redirect
    post personal_export_path, params: { current_password: PASSWORD }
    assert_response :ok
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      assert_equal image.jpeg, zip.read("photos/#{image.id}.jpg").b
      assert_equal "Itinerary", zip.read("files/#{file.id}.bin")
      zip.each do |entry|
        assert_private entry.name
        assert_private entry.get_input_stream.read.b
      end
    end
    portable = @root.join("portable")
    BoardExports::Portable.new(portable).run
    portable.glob("**/*").select(&:file?).each { |path| assert_private path.binread }
  end

  test "closure clears only the author's earlier details, including held files on withdrawn posts" do
    owner = create_member(name: "Host", role: "owner")
    import(package do |out|
      out.image("image", @png, id: 8, post: 11, alt: "Lake", source_file: IMAGE)
      out.image("attachment", "Itinerary", id: 9, post: 11, name: "trip.txt", released: false, source_file: FILE)
    end)
    image, file = PostImage.sole, PostAttachment.held.sole
    identity = ArchiveIdentity.find_by!(member: image.member)
    author = ArchiveIdentity.claim!(identity.issue!(owner, PASSWORD), PASSWORD, PASSWORD)
    image.post.update_column(:removed_at, Time.current)
    forum = Category.create!(name: "Club").forums.create!(name: "Trips")
    second = forum.start_topic(author, "Another walk", "Outdoors").posts.sole
    local = PostImage.create!(post: second, member: author, alt_text: "Swans", jpeg: image.jpeg)
    released = PostAttachment.hold!(second, "guide.txt", "Guide", source_file: FILE)
    released.update!(released_at: Time.current)
    other = forum.start_topic(owner, "Other photos", "Wildlife").posts.sole
    retained = PostAttachment.hold!(other, "manual.txt", "Manual", source_file: FILE)
    AccountClosure.reapply!(author, confirmation: author.name)
    [image, file, released].each { |record| assert_nil record.reload.source_file }
    assert_equal FILE, retained.reload.source_file
    assert_equal "Lake", image.alt_text
    assert_equal "Itinerary", file.verified_bytes
    assert_equal "Guide", released.verified_bytes
    assert released.released_at?
    ENV["PRESERVE_POST_FILES"] = "yes"
    assert_not exported.fetch("image").find { |r| r["id"] == local.id }.key?("source_file")
  end

  test "bad metadata and unrelated record types fail package validation before importing anything" do
    %w[image attachment avatar mail_file draft_file member].each do |kind|
      path = package do |out|
        if %w[image attachment].include?(kind)
          out.image(kind, @png, id: 8, post: 11, source_file: nil)
        else
          out.add(kind, id: 8, source_file: FILE)
        end
      end
      assert_no_difference %w[Member.count Post.count PostImage.count PostAttachment.count MoveReceipt.count] do
        error = assert_raises(BoardMove::Invalid) { BoardMove::Package.new(path).each { |_| } }
        assert_match(/source file metadata/, error.message)
        assert_private error.message
      end
    end
  end

  private

  def assert_private(bytes)
    refute_match(/private-negative|private-notes|Private caption|source_file/, bytes)
  end

  def assert_encrypted(record, expected)
    assert_equal expected, record.source_file
    assert_private record.read_attribute_before_type_cast(:source_file)
    assert_raises(ActiveRecord::ReadonlyAttributeError) { record.source_file = nil }
  end

  def package
    path = Pathname.new(Dir.mktmpdir("source", @root)).realpath
    date = 3.days.ago.to_i
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "phpbb33")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 1, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 1, name: "Photographer", time: date, body: "First post")
        records.finish
      end
      out.add("section", id: 1, name: "Gallery club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Photographer", time: date, signature: "", status: "active")
      yield out
    end
    path
  end

  def import(path, staged: false)
    job = BoardMove::Import.new(path, source: "gallery")
    assert_no_difference %w[Post.count PostImage.count PostAttachment.count MoveReceipt.count] do
      job.run
    end
    if staged
      BoardMove::StagedImport.new(path, source: "gallery").resume!(apply: job.approval, batch_size: 1)
    else
      BoardMove::Import.new(path, source: "gallery").run(apply: job.approval)
    end
    job
  end

  def exported
    path = @root.join("returned")
    path.mkdir(0o700)
    BoardMove::Export.run(path)
    rows = []
    BoardMove::Package.new(path).each { |row| rows << row }
    rows.group_by { |row| row["type"] }
  end
end
