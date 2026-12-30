require "test_helper"

class PhotoLayoutMoveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @jpeg = File.open(file_fixture("landscape.png"), "rb") { |file| BoardImage.process!(file) }
    @date = 5.days.ago.to_i
    @text = "¡Qué día!\n[attachment=74]\nBack at sunset\n{{photo:74}}"
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a guest can see the right photo in its paragraph only after the owner opens the forum" do
    path = package("mybb18", @text)
    trial = job(path)
    assert_no_difference %w[Post.count PostImage.count MoveReceipt.count] do
      trial.run
    end
    job(path).run(apply: trial.approval)
    post = Post.order(:id).first
    image = PostImage.sole
    assert_not_equal 74, image.id
    assert_equal post.id, image.post_id
    assert_equal "¡Qué día!\n{{photo:#{image.id}}}\nBack at sunset\n{{photo-unavailable:74}}", post.body
    assert_equal 1, MoveReceipt.sole.retained("inline_photo")
    photo_url = post_image_path(post, image)
    get photo_url
    assert_response :not_found
    post.topic.forum.update!(access_mode: "public")
    get topic_path(post.topic)
    assert_response :ok
    assert_select "#post-#{post.id} .inline-photo img[src=?][alt=?]", photo_url, "Evening", count: 1
    assert_select "#post-#{post.id} .post-photos img", 0
    assert_operator response.body.index("¡Qué día!"), :<, response.body.index(photo_url)
    assert_operator response.body.index(photo_url), :<, response.body.index("Back at sunset")
    get photo_url
    assert_response :ok
    assert_equal "image/jpeg", response.media_type
    assert_equal image.jpeg, response.body.b
    return_path = folder("returned")
    counts = BoardMove::Export.run(return_path)
    assert_equal 1, counts["inline_photo"]
    placements = []
    BoardMove::Package.new(return_path).each { |row| placements << row if row["type"] == "inline_photo" }
    assert_equal [post.id, image.id, 2, Digest::SHA256.hexdigest(post.body)],
      placements.sole.values_at("post", "image", "line", "body_sha256")
    post.topic.forum.update!(access_mode: "staff")
    get photo_url
    assert_response :not_found
  end

  test "SMF and phpBB layouts follow the mapped image after Unicode, CRLF and quote normalization" do
    %w[smf20 smf21 phpbb30 phpbb31 phpbb32 phpbb33].each do |engine|
      token = case engine
      when "smf20" then "[Photo attached below]"
      when "smf21" then "[attach id=74 width=50]Evening.jpg[/attach]"
      else "[attachment=0]Evening.jpg[/attachment]"
      end
      quote = engine.start_with?("phpbb") ? '[quote="Márta" post_id=100 time=7 user_id=4]' : '[quote author=Márta date=7]'
      raw = "#{quote}Café[/quote]\r\n#{token}\r\nÁrbol"
      path = package(engine, raw, filename: engine)
      trial = job(path, engine)
      trial.run
      BoardMove::StagedImport.new(path, source: engine).resume!(apply: trial.approval, batch_size: 1)
      post = mapped(engine)
      image = PostImage.where(post: post).sole
      assert_equal "[quote=Márta]Café[/quote]\r\n{{photo:#{image.id}}}\nÁrbol", post.body, engine
      assert_equal "bbcode", post.markup
      assert_equal 1, MoveReceipt.find_by!(source: engine).retained("inline_photo")
    end
  end

  test "misplaced, repeated and altered layout records abort before commitment" do
    [{ image: 72 }, { post: 99 }, { line: 1 }, { line: 0 }, { line: "2" }, { image: 74.0 },
     { body_sha256: "a" * 64 }, { unexpected: "new" }, { duplicate: true }, { foreign: true }].each_with_index do |details, index|
      path = package("mybb18", @text, filename: "bad#{index}", **details)
      assert_no_difference %w[Post.count Member.count MoveReceipt.count ImportReference.count PostImage.count] do
        assert_raises(BoardMove::Invalid, details.inspect) { job(path).run }
      end
    end
  end

  test "protected text cannot become a photo even if the package claims it has a position" do
    %w[b s u i list code quote spoiler url php nobbc].each do |tag|
      raw = "[#{tag}]\n[attachment=74]\n[/#{tag}]"
      path = package("mybb18", raw, filename: tag)
      assert_raises(BoardMove::Invalid) { job(path).run }
    end
    assert_empty PostImage.all
  end

  test "a photo over the post limit is retained as a held file and reported separately" do
    path = package("mybb18", @text, extra: PostImage::PER_POST)
    trial = job(path)
    trial.run
    job(path).run(apply: trial.approval)
    post = mapped("club")
    assert_equal PostImage::PER_POST, PostImage.where(post: post).count
    attachment = PostAttachment.held.sole
    assert_equal post.id, attachment.post_id
    assert_not_empty attachment.verified_bytes
    assert_includes post.body, "[attachment=74]"
    assert_includes post.body, "{{photo-unavailable:74}}"
    assert_equal 1, MoveReceipt.sole.outcomes.dig("image", "held")
    assert_equal 1, MoveReceipt.sole.outcomes.dig("inline_photo", "skipped")
    assert_equal 0, MoveReceipt.sole.outcomes.dig("inline_photo", "retained")
  end

  test "an old transfer without a layout cannot activate native attachment text" do
    path = package("mybb18", @text, without_layout: true)
    trial = job(path)
    trial.run
    job(path).run(apply: trial.approval)
    assert_equal @text.sub("{{photo:", "{{photo-unavailable:"), mapped("club").body
    assert_equal 0, MoveReceipt.sole.retained("inline_photo")
  end

  test "malformed earlier BBCode leaves a declared photo attached without discarding the post" do
    text = "[list]No list items[/list]\n[attachment=74]"
    path = package("mybb18", text)
    trial = job(path)
    trial.run
    job(path).run(apply: trial.approval)
    assert_equal text, mapped("club").body
    assert_equal mapped("club").id, PostImage.sole.post_id
    assert_equal 1, MoveReceipt.sole.outcomes.dig("inline_photo", "skipped")
    assert trial.issues.any? { |row| row["reason"].include?("Post formatting") }
  end

  test "a literal marker at the body limit stays inert without truncating the post" do
    suffix = "\n[attachment=74]\n{{photo:74}}"
    text = "a" * (100_000 - suffix.length) + suffix
    path = package("mybb18", text)
    trial = job(path)
    trial.run
    job(path).run(apply: trial.approval)
    assert_equal text.sub("[attachment=74]", "{{photo:#{PostImage.sole.id}}}").sub(/\{\{photo:74\}\}\z/, "{{image:74}}"), mapped("club").body
    assert_equal 1, MoveReceipt.sole.retained("inline_photo")
  end

  private

  def job(path, source = "club") = BoardMove::Import.new(path, source: source)
  def folder(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }
  def mapped(source) = Post.find(ImportReference.find_by!(source: source, kind: "post", original_id: 11).local_id)

  def package(engine, body, filename: "incoming", foreign: false, extra: 0, duplicate: false, without_layout: false, **overrides)
    path = folder(filename)
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, engine)
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 1, name: "Marta", time: @date, body: body)
        records.add("post", id: 12, author: 1, name: "Marta", time: @date, body: "Another post")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Marta", time: @date, signature: "", status: "active")
      unless without_layout
        digest = Digest::SHA256.hexdigest(BoardMove::LegacyMarkup.normalize(body, engine))
        (duplicate ? 2 : 1).times do
          out.add("inline_photo", **{ post: 11, image: 74, line: 2, body_sha256: digest }.merge(overrides))
        end
      end
      extra.times { |n| out.image("image", @jpeg, id: n + 1, post: 11, alt: "Other view") }
      out.image("image", @jpeg, id: 74, post: foreign ? 12 : 11, alt: "Evening")
    end
    path
  end
end
