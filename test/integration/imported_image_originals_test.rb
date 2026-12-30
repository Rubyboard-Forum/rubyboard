require "test_helper"
require "zlib"

class ImportedImageOriginalsTest < ActionDispatch::IntegrationTest
  PASSWORD = "correct horse battery staple"

  setup do
    @previous = ENV.to_h.slice("PRESERVE_IMAGE_ORIGINALS", "RUBYBOARD_MEDIA_MIB")
    ENV.delete("PRESERVE_IMAGE_ORIGINALS")
    ENV["RUBYBOARD_MEDIA_MIB"] = "0"
    @root = Pathname.new(Dir.mktmpdir).realpath
    @host = create_member(name: "Host", role: "owner")
    @photo = source_png("Private original photo metadata")
    @avatar = source_png("Private original avatar metadata")
    @date = 5.minutes.ago.to_i
  end

  teardown do
    %w[PRESERVE_IMAGE_ORIGINALS RUBYBOARD_MEDIA_MIB].each { |name| ENV[name] = @previous[name] }
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "private import and export use processed JPEGs by default" do
    path = package("default")
    commit(path)
    assert_empty ImportedImageOriginal.all
    image, avatar = PostImage.sole, Avatar.sole
    assert_processed(image.jpeg, @photo)
    assert_processed(avatar.jpeg_data, @avatar)
    assert_equal image.jpeg.bytesize + avatar.jpeg_data.bytesize, MediaBudget.used
    expected = { "image" => [image.jpeg], "avatar" => [avatar.jpeg_data] }
    assert_equal expected, exported("normal")
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    assert_equal expected, exported("opted-out-earlier")
  end

  test "only an independently approved opt-in import retains originals, including on staged resume" do
    path = package("interrupted")
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    trial = importer(path)
    assert_no_difference %w[Member.count Post.count PostImage.count Avatar.count ImportedImageOriginal.count MoveReceipt.count] do
      trial.run
    end
    assert_empty trial.issues
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "no"
    assert_no_difference %w[Member.count Post.count PostImage.count Avatar.count ImportedImageOriginal.count MoveReceipt.count MoveCheckpoint.count] do
      assert_raises(BoardMove::Invalid) { importer(path).run(apply: trial.approval) }
      assert_raises(BoardMove::Invalid) { staged(path).resume!(apply: trial.approval) }
    end
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    assert_raises(Interrupt) { staged(path).resume!(apply: trial.approval, batch_size: 1) { raise Interrupt } }
    assert MoveCheckpoint.exists?(source: "club")
    assert_empty ImportedImageOriginal.all
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "no"
    assert_raises(BoardMove::Invalid) { staged(path).resume!(apply: trial.approval) }
    assert MoveCheckpoint.exists?(source: "club")
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    staged(path).resume!(apply: trial.approval, batch_size: 1)
    assert_empty MoveCheckpoint.all

    image, avatar = PostImage.sole, Avatar.sole
    photo_original = ImportedImageOriginal.find_by!(post_image: image)
    avatar_original = ImportedImageOriginal.find_by!(avatar: avatar)
    assert_equal @photo, photo_original.bytes_for(image)
    assert_equal @avatar, avatar_original.bytes_for(avatar)
    assert_equal [@photo.bytesize, @avatar.bytesize], [photo_original, avatar_original].map(&:byte_size)
    [photo_original, avatar_original].each do |original|
      %w[sha256 binding_digest encoded_data].each do |attribute|
        refute_includes original.read_attribute_before_type_cast(attribute), original.public_send(attribute)
      end
    end
    assert_processed(image.jpeg, @photo)
    assert_processed(avatar.jpeg_data, @avatar)
    originals = @photo.bytesize + @avatar.bytesize
    assert_equal originals, BoardUsage.new.originals
    assert_equal image.jpeg.bytesize + avatar.jpeg_data.bytesize + originals, MediaBudget.used
    assert_equal MediaBudget.used, BoardUsage.new.media

    assert_equal({ "image" => [@photo], "avatar" => [@avatar] }, exported("originals"))
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "no"
    assert_equal({ "image" => [image.jpeg], "avatar" => [avatar.jpeg_data] }, exported("processed"))
    assert_equal 2, ImportedImageOriginal.count
  end

  test "the public, member and ordinary portable exports expose only the processed pictures" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    commit(package("incoming-visibility"))
    image, avatar = PostImage.sole, Avatar.sole
    post = image.post
    member = claim(image.member)
    visitor = open_session
    visitor.get post_image_path(post, image)
    visitor.assert_response :not_found
    post.topic.forum.update!(access_mode: "public")
    visitor.get post_image_path(post, image)
    visitor.assert_response :ok
    assert_equal image.jpeg, visitor.response.body.b
    visitor.get member_avatar_path(member, version: member.avatar_version)
    visitor.assert_response :ok
    assert_equal avatar.jpeg_data, visitor.response.body.b

    enter(member)
    post personal_export_path, params: { current_password: PASSWORD }
    assert_response :ok
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      assert_equal image.jpeg, zip.read("photos/#{image.id}.jpg").b
      assert_equal avatar.jpeg_data, zip.read("avatar.jpg").b
      assert_not_includes zip.read("data.jsonl"), "imported_image_original"
      zip.each { |entry| refute_match(/Private original (?:photo|avatar) metadata/, entry.get_input_stream.read.b) }
    end
    owner_export = @root.join("portable")
    BoardExports::Portable.new(owner_export).run
    assert_equal image.jpeg, owner_export.join("image-#{image.id}.jpg").binread
    assert_equal avatar.jpeg_data, owner_export.join("avatar-#{avatar.id}.jpg").binread
    assert_no_originals(owner_export)
    public_archive = @root.join("archive")
    BoardExports::Archive.new(public_archive).run
    assert_equal image.jpeg, public_archive.join("image-#{image.id}.jpg").binread
    assert_no_originals(public_archive)
  end

  test "fresh bindings reject a changed photo destination, owner, processed JPEG or avatar version" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    commit(package("binding"))
    image, avatar = PostImage.sole, Avatar.sole
    photo_original = ImportedImageOriginal.find_by!(post_image: image)
    avatar_original = ImportedImageOriginal.find_by!(avatar: avatar)
    post = image.post
    other_post = post.topic.posts.where.not(id: post.id).sole
    PostImage.where(id: image.id).update_all(post_id: other_post.id)
    assert_nil photo_original.bytes_for(image)
    PostImage.where(id: image.id).update_all(post_id: post.id)
    Post.where(id: post.id).update_all(member_id: @host.id)
    assert_nil photo_original.bytes_for(image)
    Post.where(id: post.id).update_all(member_id: image.member_id)
    assert_equal @photo, photo_original.bytes_for(image)
    PostImage.where(id: image.id).update_all(jpeg: avatar.jpeg_data)
    assert_nil photo_original.bytes_for(image)
    avatar.member.update_column(:avatar_version, "new-version")
    assert_nil avatar_original.bytes_for(avatar)

    path = directory("stale")
    BoardMove::Export.run(path)
    rows = read_media(path)
    assert_equal({ "image" => [avatar.jpeg_data], "avatar" => [avatar.jpeg_data] }, rows)
    warnings = []
    BoardMove::Package.new(path).each { |row| warnings << row if row["type"] == "issue" && row["reason"].include?("Original image no longer matches") }
    assert_equal %w[avatar image], warnings.pluck("kind").sort
    assert_no_originals(path)
  end

  test "corrupt sealed originals fail an opt-in move while the default transfer remains usable" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    commit(package("corrupt"))
    image = PostImage.sole
    original = ImportedImageOriginal.find_by!(post_image: image)
    ImportedImageOriginal.where(id: original.id).update_all("encoded_data = 'damaged ciphertext'")
    assert_raises(ImportedImageOriginal::Invalid) { BoardMove::Export.run(directory("bad-return")) }
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "no"
    assert_equal [image.jpeg], exported("processed-fallback").fetch("image")
  end

  test "real avatar replacement and removal of the imported image permanently erase originals" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    commit(package("replace"))
    image, avatar = PostImage.sole, Avatar.sole
    original = ImportedImageOriginal.find_by!(avatar: avatar)
    member = claim(image.member)
    image.post.topic.forum.update!(access_mode: "public")
    enter(member)
    version = member.avatar_version
    old_jpeg = avatar.jpeg_data
    assert_difference "ImportedImageOriginal.count", -1 do
      patch avatar_path, params: { avatar_upload: fixture_file_upload("landscape.png", "image/png") }
      assert_redirected_to edit_avatar_path
    end
    assert_not_equal version, member.reload.avatar_version
    assert_equal old_jpeg, avatar.reload.jpeg_data
    assert_nil original.bytes_for(avatar)
    assert_difference "ImportedImageOriginal.count", -1 do
      delete post_image_path(image.post, image)
      assert_response :see_other
    end
    assert_empty PostImage.all
    assert_equal avatar.jpeg_data.bytesize, MediaBudget.used
    assert_equal({ "avatar" => [avatar.jpeg_data] }, exported("after-removal"))
  end

  test "avatar removal, parent deletion and account closure cascade the retained data without discarding published photos" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    commit(package("closure", images: 2))
    image, extra = PostImage.order(:id).to_a
    avatar = Avatar.sole
    member = claim(image.member)
    Avatar.remove!(member)
    assert_not ImportedImageOriginal.exists?(avatar_id: avatar.id)
    extra.destroy!
    assert_not ImportedImageOriginal.exists?(post_image_id: extra.id)
    assert_equal 1, ImportedImageOriginal.count
    AccountClosure.reapply!(member, confirmation: member.name)
    assert_empty ImportedImageOriginal.all
    assert PostImage.exists?(image.id)
    assert_equal image.jpeg.bytesize, MediaBudget.used
    assert_equal [image.jpeg], exported("after-closure").fetch("image")
  end

  test "photo-cap conversion keeps only the processed JPEG as a held attachment" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    path = package("cap", images: PostImage::PER_POST + 1)
    trial = commit(path)
    assert_equal PostImage::PER_POST, PostImage.count
    assert_equal PostImage::PER_POST, ImportedImageOriginal.where.not(post_image_id: nil).count
    file = PostAttachment.held.sole
    assert_processed(file.verified_bytes, @photo)
    assert_equal 1, MoveReceipt.sole.outcomes.dig("image", "held")
    assert trial.issues.any? { |row| row["reason"].include?("original bytes omitted") }
    assert_equal [file.verified_bytes], exported("cap-return").fetch("attachment")
  end

  test "the member photo allowance still uses the visible JPEG and excess images convert without their originals" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    jpeg = BoardImage.process!(StringIO.new(@photo))
    stub_const(PostImage, :MEMBER_QUOTA, jpeg.bytesize) do
      trial = commit(package("allowance", images: 2))
      assert_equal 1, PostImage.count
      image = PostImage.sole
      assert_equal jpeg.bytesize, PostImage.bytes_for(image.member)
      assert_equal @photo, ImportedImageOriginal.find_by!(post_image: image).bytes_for(image)
      assert_equal jpeg, PostAttachment.held.sole.verified_bytes
      assert trial.issues.any? { |row| row["reason"].include?("Photo allowance exceeded") && row["reason"].include?("original bytes omitted") }
    end
  end

  test "each separately opted-in return to RubyBoard preserves the same originals with fresh bindings" do
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    commit(package("first"))
    image, avatar = PostImage.sole, Avatar.sole
    path = directory("private-return")
    BoardMove::Export.run(path)
    trial = BoardMove::Import.new(path, source: "second")
    trial.run
    BoardMove::Import.new(path, source: "second").run(apply: trial.approval)
    second_image = PostImage.find(ImportReference.find_by!(source: "second", kind: "image", original_id: image.id).local_id)
    second_member = ImportReference.find_by!(source: "second", kind: "author", original_id: avatar.member_id).local_id
    second_avatar = Avatar.find_by!(member_id: second_member)
    assert_not_equal [image.id, avatar.id], [second_image.id, second_avatar.id]
    assert_equal @photo, ImportedImageOriginal.find_by!(post_image: second_image).bytes_for(second_image)
    assert_equal @avatar, ImportedImageOriginal.find_by!(avatar: second_avatar).bytes_for(second_avatar)
    assert_equal 4, ImportedImageOriginal.count
    assert_equal({ "image" => [@photo, @photo], "avatar" => [@avatar, @avatar] }, exported("twice-transferred"))
  end

  test "the media budget includes retained bytes and a lower quota after trial rolls the import back" do
    @photo = source_png("Large source-only metadata " + "a" * 600.kilobytes)
    @avatar = source_png("Large avatar-only metadata " + "b" * 600.kilobytes)
    ENV["PRESERVE_IMAGE_ORIGINALS"] = "yes"
    path = package("low-budget")
    trial = importer(path)
    trial.run
    ENV["RUBYBOARD_MEDIA_MIB"] = "1"
    assert_no_difference %w[Member.count Forum.count Post.count PostImage.count Avatar.count ImportedImageOriginal.count ImportReference.count MoveReceipt.count] do
      assert_raises(BoardImage::Invalid) { importer(path).run(apply: trial.approval) }
    end
    assert_equal 0, MediaBudget.used
    ENV["RUBYBOARD_MEDIA_MIB"] = "2"
    importer(path).run(apply: trial.approval)
    assert_equal @photo.bytesize + @avatar.bytesize, BoardUsage.new.originals
    assert_operator MediaBudget.used, :>, 1.megabyte
    assert_operator MediaBudget.used, :<, 2.megabytes
  end

  private

  def source_png(metadata)
    input = File.binread(file_fixture("landscape.png"))
    chunk = "tEXt".b + "Comment\0#{metadata}".b
    input.byteslice(0...-12) + [chunk.bytesize - 4].pack("N") + chunk + [Zlib.crc32(chunk)].pack("N") + input.byteslice(-12..)
  end

  def assert_processed(processed, original)
    assert processed.start_with?(BoardImage::JPEG_HEADER)
    assert processed.end_with?(BoardImage::JPEG_END)
    assert_not_equal original, processed
    refute_match(/Private original (?:photo|avatar) metadata/, processed)
  end

  def assert_no_originals(path)
    path.children.select(&:file?).each do |file|
      refute_match(/Private original (?:photo|avatar) metadata/, file.binread)
    end
  end

  def directory(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }
  def importer(path) = BoardMove::Import.new(path, source: "club")
  def staged(path) = BoardMove::StagedImport.new(path, source: "club")

  def commit(path)
    trial = importer(path)
    trial.run
    importer(path).run(apply: trial.approval)
    trial
  end

  def exported(name)
    path = directory(name)
    BoardMove::Export.run(path)
    read_media(path)
  end

  def read_media(path)
    rows = Hash.new { |hash, key| hash[key] = [] }
    package = BoardMove::Package.new(path)
    package.each { |row| rows[row["type"]] << package.bytes(row) if %w[image avatar attachment].include?(row["type"]) }
    rows
  end

  def claim(member)
    identity = ArchiveIdentity.find_by!(member: member)
    ArchiveIdentity.claim!(identity.issue!(@host, PASSWORD), PASSWORD, PASSWORD)
  end

  def enter(member)
    post session_path, params: { email: member.name, password: PASSWORD }
    assert_response :redirect
  end

  def package(name, images: 1)
    path = directory(name)
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "phpbb33")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 1, title: "Synthetic pictures", pinned: false, locked: false)
        records.add("post", id: 1, author: 1, name: "Photographer", time: @date, body: "First post")
        records.add("post", id: 2, author: 1, name: "Photographer", time: @date, body: "Another post")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Photographer", time: @date, signature: "", status: "active")
      images.times { |index| out.image("image", @photo, id: 100 + index, post: 1, alt: "Landscapes") }
      out.image("avatar", @avatar, member: 1)
    end
    path
  end
end
