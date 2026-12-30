require "test_helper"

class ArtworkMoveTest < ActionDispatch::IntegrationTest
  RAIN = Base64.strict_decode64("R0lGODlhDgAOAIAAAEdwTAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQFAAAAACwAAAAADgAOAAACDIyPqcvtD6OctNqrCgA7").freeze
  STAR = Base64.strict_decode64("R0lGODlhEwATAIAAAEdwTAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQFAAAAACwAAAAAEwATAAACEYyPqcvtD6OctNqLs968e1cAADs=").freeze

  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @smile = { "kind" => "smiley", "id" => 5, "label" => "Rain", "codes" => [":rain:", ":rainy:", ":)"],
      "smiley_set" => "club", "popup" => true, "visible" => true, "row" => 2, "position" => 3, "forum" => 0 }
    @icon = @smile.except("smiley_set", "popup").merge("kind" => "icon", "label" => "Star", "codes" => [], "forum" => 1)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "rehearsal, staged import and private export preserve both images, aliases, variant and independent links" do
    path = transfer
    trial = BoardMove::Import.new(path, source: "club")
    assert_no_difference %w[ForumArtwork.count ForumArtworkLink.count ForumArtworkVariant.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_equal 2, MoveReceipt.sole.outcomes.dig("artwork", "held")
    assert_equal 1, MoveReceipt.sole.retained("artwork_variant")
    assert_equal 2, MoveReceipt.sole.retained("artwork_link")
    assert_equal 1, MoveReceipt.sole.review[:partial_mapping]["smileys"]
    assert_equal 1, MoveReceipt.sole.review[:partial_mapping]["message_icons"]
    assert_equal 2, MoveReceipt.sole.review[:partial_mapping]["smiley_files"]
    assert_equal 1, BoardMove::Inventory.review("smf21", { "smileys" => 1 }, {})[:no_mapping]["smileys"]
    assert_empty ForumArtwork.published
    face = ForumArtwork.find_by!(kind: "smiley")
    assert_equal RAIN, face.original
    assert_equal STAR, face.variants.sole.original
    refute_includes face.encoded_original_before_type_cast, Base64.strict_encode64(RAIN)
    refute_includes face.variants.sole.encoded_original_before_type_cast, Base64.strict_encode64(STAR)
    assert_equal RAIN.bytesize + STAR.bytesize * 2 + ForumArtwork.sum("length(preview)"), BoardUsage.new.artwork
    assert_equal BoardUsage.new.artwork, MediaBudget.used
    assert_equal @smile["codes"], face.codes
    assert_equal [":rain:", ":rainy:"], face.shortcuts
    assert face.preview.start_with?(BoardImage::PNG_HEADER)
    icon = ForumArtwork.find_by!(kind: "icon")
    assert_equal Topic.sole.forum, icon.forum
    assert_equal Post.sole, icon.links.where.not(post_id: nil).sole.post
    assert_equal Topic.sole, icon.links.where.not(topic_id: nil).sole.topic
    exported = folder("exported")
    BoardMove::Export.run(exported)
    comparison = BoardMove::ContentComparison.compare(path, exported)[:comparisons]
    %w[artwork artwork_link artwork_variant].each do |kind|
      assert_equal({ matched: kind == "artwork_variant" ? 1 : 2, missing: 0, added: 0 }, comparison.fetch(kind))
    end
  end

  test "owner reviews first, shortcuts avoid code and URLs, scoped icon requires read access, withdrawal takes effect" do
    import!
    owner = create_member(role: "owner", name: "Host")
    face = ForumArtwork.find_by!(kind: "smiley")
    icon = ForumArtwork.find_by!(kind: "icon")
    get forum_artwork_path(face)
    assert_response :not_found
    sign_in(owner)
    get admin_import_audit_path("club")
    assert_select "a[href=?]", admin_forum_artworks_path("club")
    get admin_forum_artworks_path("club")
    assert_response :ok
    assert_select ".art-review", 2
    get preview_admin_forum_artwork_path(face)
    assert_response :ok
    assert_equal "image/png", response.media_type
    assert_equal face.preview, response.body.b
    [face, icon].each do |entry|
      patch admin_forum_artwork_path(entry), params: { visibility: "show" }
      assert_response :see_other
      assert entry.reload.enabled_at
    end
    get topic_path(Topic.sole)
    assert_response :ok
    assert_select ".discussion-icon", 2
    assert_select ".body .board-face-#{face.id}", 1
    get smiley_styles_path
    assert_response :ok
    assert_equal "text/css", response.media_type
    assert_includes response.body, forum_artwork_path(face)
    html = PostMarkup.render("[code]:rain:[/code] https://example.test/:rain: :rain: :)", "bbcode",
      smileys: { ":rain:" => face })
    assert_equal 1, html.scan("board-face-").size
    assert_includes html, "face-0"
    guest = open_session
    guest.get forum_artwork_path(face)
    assert_equal 200, guest.response.status
    assert_equal face.preview, guest.response.body.b
    guest.get forum_artwork_path(icon)
    assert_equal 404, guest.response.status
    patch admin_forum_artwork_path(face), params: { visibility: "hide" }
    guest.get forum_artwork_path(face)
    assert_equal 404, guest.response.status
    assert_equal RAIN, face.reload.original
  end

  test "ordinary member cannot preview or publish and conflicting shortcuts cannot both become active" do
    import!
    face = ForumArtwork.find_by!(kind: "smiley")
    sign_in(create_member)
    get admin_forum_artworks_path("club")
    assert_response :forbidden
    get preview_admin_forum_artwork_path(face)
    assert_response :forbidden
    patch admin_forum_artwork_path(face), params: { visibility: "show" }
    assert_response :forbidden
    refute face.reload.enabled_at
    other = face.dup
    other.update!(source: "another")
    other.set_published!(true)
    assert_raises(ForumArtwork::Conflict) { face.set_published!(true) }
    refute face.reload.enabled_at
  end

  test "a native edit keeps the new image and blocks restoration of a stale original" do
    history = Struct.new(:artwork_records) do
      def save_artwork(id, data) = artwork_records << { "id" => id, "data" => data }
    end.new([])
    source = BoardMove::NativeArtwork::Entry.new(fields: @smile, bytes: RAIN, variants: { "dark" => STAR })
    native = BoardMove::NativeArtwork::Entry.new(fields: @smile.merge("id" => 30), bytes: STAR, variants: {}, path: "rain.png")
    issues = []
    archive = BoardMove::ArtworkOriginals.new(history, ->(*args) { issues << args })
    archive.save([[source, ["rain.png"]]], { native.key => native })
    copy = native.dup
    archive.recover({ copy.key => copy })
    assert_equal RAIN, copy.bytes
    assert_equal STAR, copy.variants["dark"]
    assert_empty issues
    native.fields["label"] = "New"
    archive.recover({ native.key => native })
    assert_equal STAR, native.bytes
    assert_empty native.variants
    assert_equal 1, issues.size
  end

  test "unreadable files, invalid aliases and links to missing parents fail the whole rehearsal" do
    assert_raises(BoardMove::Invalid) { BoardMove::ArtworkImage.new("<svg/>") }
    assert_raises(BoardMove::Invalid) { BoardMove::ArtworkImage.new(RAIN + "extra") }
    assert_raises(BoardMove::Invalid) { BoardMove::ArtworkImage.new(RAIN.dup.tap { |s| s[6, 2] = [193].pack("v") }) }
    assert_raises(BoardMove::Invalid) { BoardMove::ArtworkRecord.validate!(@smile.merge("codes" => ["a\nb"])) }
    assert_raises(BoardMove::Invalid) { BoardMove::ArtworkRecord.validate!(@icon.merge("codes" => [":)"])) }
    assert_no_difference %w[ForumArtwork.count ForumArtworkLink.count ForumArtworkVariant.count] do
      assert_raises(ActiveRecord::RecordNotFound, BoardMove::Invalid) do
        BoardMove::Import.new(transfer(post: 12), source: "club").run
      end
    end
  end

  test "only ordinary files in the right artwork directory are read and writes roll back without replacing anything" do
    dir = @root.join("images/smilies")
    dir.mkpath
    media = BoardMove::NativeMedia.new(nil, "phpbb33", root: @root.to_s)
    file = dir.join("old.gif")
    file.binwrite(RAIN)
    assert_equal RAIN, media.artwork_bytes("images/smilies/old.gif", "smiley")
    File.symlink(file, dir.join("link.gif"))
    File.link(file, dir.join("share.gif"))
    %w[images/smilies/link.gif images/smilies/share.gif images/smilies/../smilies/old.gif].each do |path|
      assert_raises(BoardMove::Invalid) { media.artwork_bytes(path, "smiley") }
    end
    assert_raises(BoardMove::Invalid) { media.artwork_bytes("images/smilies/old.gif", "icon") }
    name = "images/smilies/rb1234567890abcdef.png"
    img = BoardMove::ArtworkImage.new(RAIN)
    media.write_artwork(name, "smiley", img)
    assert_equal img.png, @root.join(name).binread
    assert_raises(BoardMove::Invalid) { media.write_artwork(name, "smiley", img) }
    media.rollback
    refute @root.join(name).exist?
    assert_equal RAIN, file.binread
  end

  private

  def import!
    path = transfer
    trial = BoardMove::Import.new(path, source: "club")
    trial.run
    BoardMove::Import.new(path, source: "club").run(apply: trial.approval)
  end

  def folder(name)
    @root.join(name).tap { |dir| dir.mkdir(0o700) }
  end

  def transfer(post: 11)
    path = folder("incoming")
    stamp = Time.utc(2025, 6, 1, 23, 55).to_i
    BoardMove::Package.new(path).write("smf21") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "smf21")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 17, name: "Marta", time: stamp, body: "Evening :rain:", markup: "bbcode")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Marta", time: stamp, signature: "", status: "active")
      out.add("table", table: "smileys", rows: 1)
      out.add("table", table: "message_icons", rows: 1)
      out.add("table", table: "smiley_files", rows: 2)
      out.image("artwork", RAIN, **@smile)
      out.image("artwork_variant", STAR, smiley: 5, smiley_set: "dark")
      out.image("artwork", STAR, **@icon)
      out.add("artwork_link", kind: "post", target: post, icon: 5)
      out.add("artwork_link", kind: "topic", target: 2, icon: 5)
    end
    path
  end
end
